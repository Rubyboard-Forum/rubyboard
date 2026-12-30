require "tmpdir"
require "sqlite3"
require_relative "instance"

module Board
  class Instance
    def install!
      prepare_directory! do |candidate|
        result = yield candidate
        candidate.check_schema!
        result
      end
    end

    # Shared for normal operations, exclusive during a migration. Pass the
    # descriptor to exec so the lock lasts through Rails/Puma shutdown.
    def operation_lock(exclusive: false)
      handle = File.open(dir)
      return handle if handle.flock((exclusive ? File::LOCK_EX : File::LOCK_SH) | File::LOCK_NB)
      handle.close
      raise "Board busy. Stop the server and scheduled jobs for offline work, or wait for it to finish."
    end

    def check_schema!(upgrade: false)
      shipped = ROOT.glob("db/migrate/*.rb").map { |file| file.basename.to_s.split("_").first }.sort
      installed = postgresql? ? postgres.versions(database_identity) : sqlite_versions
      unless installed.any? && shipped.take(installed.size) == installed
        raise "Unknown migration history. Use the matching source and backup. Downgrades are disabled."
      end
      raise "Pending migrations. Stop the server and run bin/board upgrade." if !upgrade && installed != shipped
    rescue SQLite3::Exception => error
      raise "Cannot verify the board schema (#{error.class}). Check the database before continuing."
    end

    def pending_move?
      return postgres.pending_move?(database_identity) if postgresql?
      SQLite3::Database.open(database.to_s, readonly: true) do |db|
        db.get_first_value("SELECT 1 FROM sqlite_master WHERE type='table' AND name='move_checkpoints'") &&
          db.get_first_value("SELECT 1 FROM move_checkpoints LIMIT 1")
      end
    end

    private

    def sqlite_versions
      SQLite3::Database.open(database.to_s, readonly: true) do |db|
        db.busy_timeout(5000)
        db.execute("SELECT version FROM schema_migrations ORDER BY version").flatten
      end
    end
  end
end
