require_relative "runtime"
require_relative "sqlite_transfer"

module Board
  class MoveToPostgres
    def initialize(source, target)
      @source = source
      @target = target
    end

    def run!
      @source.check_directory!
      raise "Choose an existing SQLite board as the source." if @source.postgresql? || !@source.database.file?
      raise "Choose a new PostgreSQL destination." unless @target.postgresql?
      lock = @source.operation_lock(exclusive: true)
      @target.check_unused_directory!
      @target.postgres.preflight!
      @target.postgres.with_empty_database do
        @target.prepare_directory!(recover_from: @source) do |candidate|
          candidate.save_host!(ENV.fetch("RUBYBOARD_HOST")) unless candidate.saved_host
          candidate.copy_mail_key_from(@source)
          copy_media(candidate)
          Dir.mktmpdir("sqlite-transfer-", candidate.dir.to_s) do |directory|
            snapshot = standalone_copy(Pathname.new(directory))
            Runtime.prepare_database!(candidate, empty: true)
            require_relative "../../config/environment"
            result = SqliteTransfer.new(source: snapshot, target: ActiveRecord::Base.connection).run!
            PostSearch::Index.rebuild!
            candidate.postgres.register!(candidate.database_identity)
            candidate.check_schema!
            result
          end
        end
      end
    rescue SqliteTransfer::Error => error
      raise "#{error.message} Keep the incomplete PostgreSQL database offline and use a fresh empty database to retry."
    ensure
      lock&.close
    end

    private

    def standalone_copy(workspace)
      working = workspace.join("working.sqlite3")
      inputs = %w[-wal -journal].map { |suffix| Pathname.new("#{@source.database}#{suffix}") }
      inputs.unshift(@source.database)
      before = inputs.map { |path| file_state(path) }
      FileUtils.copy_file(@source.database, working)
      %w[-wal -journal].each do |suffix|
        file = Pathname.new("#{@source.database}#{suffix}")
        FileUtils.copy_file(file, "#{working}#{suffix}") if file.exist?
      end
      raise "The SQLite files changed during the copy. Stop other writers before retrying." unless before == inputs.map { |path| file_state(path) }
      path = workspace.join("transfer.sqlite3")
      File.open(path, "wx", 0o600) {}
      SQLite3::Database.open(working.to_s) do |source|
        SQLite3::Database.open(path.to_s) do |target|
          backup = SQLite3::Backup.new(target, "main", source, "main")
          begin
            raise "Could not make a standalone SQLite copy." unless backup.step(-1) == SQLite3::Constants::ErrorCode::DONE
          ensure
            backup.finish
          end
          target.execute("PRAGMA journal_mode = DELETE")
        end
      end
      path
    rescue SQLite3::Exception
      raise "Could not make a standalone SQLite copy. Verify the stopped source before retrying."
    end

    def file_state(path)
      return unless path.exist?
      stat = path.lstat
      [stat.dev, stat.ino, stat.size, stat.mtime, stat.ctime]
    end

    def copy_media(candidate)
      source = @source.dir.join("files")
      return unless source.directory?
      source.find do |path|
        if path.symlink? || !(path.directory? || (path.file? && path.stat.nlink == 1))
          raise "Cannot move links or special files in the private media directory."
        end
        next if path.directory?
        target = candidate.dir.join("files", path.relative_path_from(source))
        target.dirname.mkpath
        FileUtils.copy_file(path, target)
      end
    end
  end
end
