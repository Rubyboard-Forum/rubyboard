require_relative "lifecycle"
require_relative "../../app/models/board_image"

module Board
  class Instance
    # Exercise the intended volume without creating the board, keys or setup code.
    def preflight!
      check_location!
      raise "Choose an unused data directory." if dir.exist?
      parent = dir.parent.ascend.find(&:exist?)
      raise "The nearest existing parent must be a directory." unless parent&.directory?

      Dir.mktmpdir(".rubyboard-check-", parent.to_s) do |tmp|
        workspace = Pathname.new(tmp)
        check_filesystem!(workspace)
        check_sqlite!(workspace) unless postgresql?
      end
      check_images!
      postgres.preflight! if postgresql?
    end

    private

    def check_filesystem!(workspace)
      File.open(workspace) do |handle|
        raise "Directory locks are unavailable." unless handle.flock(File::LOCK_EX | File::LOCK_NB)
        File.open(workspace) do |other|
          raise "Directory locks do not exclude concurrent writers." if other.flock(File::LOCK_SH | File::LOCK_NB)
        end
        sample = workspace.join("sample")
        sample.write("board")
        File.link(sample, workspace.join("snapshot"))
        sample.rename(workspace.join("renamed"))
        handle.fsync
      end
    end

    def check_sqlite!(workspace)
      SQLite3::Database.open(workspace.join("probe.sqlite3").to_s) do |db|
        raise "SQLite WAL is unavailable." unless db.get_first_value("PRAGMA journal_mode = WAL") == "wal"
        db.execute("CREATE VIRTUAL TABLE posts USING fts5(body)")
        db.execute("INSERT INTO posts VALUES ('RubyBoard')")
        raise "SQLite search failed." unless db.get_first_value("SELECT count(*) FROM posts WHERE posts MATCH 'rubyboard'") == 1
      end
    rescue SQLite3::Exception => error
      raise "Check SQLite write access and FTS5 support (#{error.class})."
    end

    def check_images!
      png = ROOT.join("app/assets/images/mountains.png").binread
      jpeg = BoardImage.new(png).convert(true)
      BoardImage.new(jpeg).convert(false)
      BoardImage.new(png).theme_artwork(96, 96)
      BoardImage.new(jpeg).theme_artwork(480, 240)
      true
    rescue BoardImage::Invalid, SystemCallError
      raise "Photo conversion failed. Check libvips tools, JPEG and PNG support and temporary storage."
    end
  end
end
