require "test_helper"
require "digest"
require "fileutils"
require "rbconfig"
require "tmpdir"
require_relative "../../ops/board/sqlite_transfer"

# Only the dedicated disposable PostgreSQL test database is eligible. Each test
# creates and removes its own random schema. No existing table is cleared.
class SqliteTransferTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @target = ActiveRecord::Base.connection
    skip "Requires the dedicated PostgreSQL migration test database" unless
      @target.adapter_name == "PostgreSQL" && @target.current_database.end_with?("_test") &&
      @target.select_value("SHOW is_superuser") == "off" &&
      ENV["RUBYBOARD_TEST_DATABASE_URL"].present?
    @original_path = @target.schema_search_path
    @schema = "transfer_test_#{SecureRandom.hex(10)}"
    @target.execute("CREATE SCHEMA #{@target.quote_table_name(@schema)}")
    @created_schema = true
    @target.schema_search_path = @schema
    @target.schema_cache.clear!
    ActiveRecord::Migration.suppress_messages { load Rails.root.join("db/postgresql_schema.rb").to_s }
    @dir = Dir.mktmpdir("sqlite-transfer-", Rails.root.join("tmp"))
    @source = File.join(@dir, "snapshot.sqlite3")
    script = <<~'CODE'
      require "active_record"
      require "sqlite3"
      ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ARGV.fetch(0))
      ActiveRecord::Migration.suppress_messages { load "db/schema.rb" }
      ActiveRecord::Base.connection_pool.disconnect!
    CODE
    raise "Could not create SQLite fixture schema" unless system(RbConfig.ruby, "-e", script, @source, chdir: Rails.root.to_s)
    File.chmod(0o600, @source)
    SQLite3::Database.open(@source) do |db|
      stamp = "2026-12-29 12:34:56.123456"
      db.execute("INSERT INTO members (id, name, created_at, updated_at, otp_secret) VALUES (?, ?, ?, ?, ?)",
        [7, "Synthetic", stamp, stamp, '{"p":"opaque-encrypted-payload"}'])
      db.execute("INSERT INTO categories (id, name) VALUES (9, 'Synthetic category')")
      db.execute("INSERT INTO forums (id, category_id, name, description, parent_id) VALUES (10, 9, 'Child', '', 20)")
      db.execute("INSERT INTO forums (id, category_id, name, description) VALUES (20, 9, 'Parent', '')")
      db.execute("INSERT INTO topics (id, forum_id, title, created_at, updated_at) VALUES (30, 10, 'Synthetic topic', ?, ?)", [stamp, stamp])
      db.execute("INSERT INTO posts (id, topic_id, member_id, body, reply_to_id, created_at, updated_at) VALUES (100, 30, 7, 'Synthetic reply', 200, ?, ?)", [stamp, stamp])
      db.execute("INSERT INTO posts (id, topic_id, member_id, body, created_at, updated_at) VALUES (200, 30, 7, 'Synthetic original', ?, ?)", [stamp, stamp])
      db.execute("INSERT INTO avatars (id, member_id, jpeg_data, created_at, updated_at) VALUES (40, 7, ?, ?, ?)",
        [SQLite3::Blob.new("\x00\xFF\x01binary".b), stamp, stamp])
      db.execute("INSERT INTO mail_budgets (month, attempts) VALUES ('2026-12', 3)")
      db.execute("INSERT INTO registration_counts (day, registrations) VALUES ('2026-12-29', 2)")
      db.execute("INSERT INTO spam_activities (day, surface, signal, total) VALUES ('2026-12-29', 'signup', 'rate', 4)")
      # Preserve the high-water mark even after a source row was deleted.
      db.execute("UPDATE sqlite_sequence SET seq = 900 WHERE name = 'posts'")
    end
  end

  teardown do
    if @created_schema
      @target.schema_search_path = @original_path
      @target.execute("DROP SCHEMA #{@target.quote_table_name(@schema)} CASCADE")
      @target.schema_cache.clear!
    end
    FileUtils.remove_entry_secure(@dir) if @dir && File.directory?(@dir)
  end

  test "copies opaque values, binary, forward self references and sequences" do
    before = Digest::SHA256.file(@source).hexdigest
    report = Board::SqliteTransfer.new(source: @source, target: @target).run!
    assert_equal 2, report.fetch(:posts)
    assert_equal 2, report.fetch(:search_rows)
    assert_equal 3, @target.select_value("SELECT attempts FROM mail_budgets WHERE month = '2026-12'")
    assert_equal 2, @target.select_value("SELECT registrations FROM registration_counts WHERE day = '2026-12-29'")
    assert_equal 4, @target.select_value("SELECT total FROM spam_activities WHERE day = '2026-12-29'")
    assert_equal 20, @target.select_value("SELECT parent_id FROM forums WHERE id = 10")
    assert_equal 200, @target.select_value("SELECT reply_to_id FROM posts WHERE id = 100")
    assert_equal '{"p":"opaque-encrypted-payload"}', @target.select_value("SELECT otp_secret FROM members WHERE id = 7")
    assert_equal "00ff0162696e617279", @target.select_value("SELECT encode(jpeg_data, 'hex') FROM avatars WHERE id = 40")
    assert_equal 901, @target.select_value("SELECT nextval(pg_get_serial_sequence('posts', 'id'))")
    assert_equal before, Digest::SHA256.file(@source).hexdigest
  end

  test "refuses a nonempty target without changing it" do
    @target.execute("INSERT INTO categories (id, name) VALUES (1, 'Existing')")
    assert_raises(Board::SqliteTransfer::Error) { Board::SqliteTransfer.new(source: @source, target: @target).run! }
    assert_equal ["Existing"], @target.select_values("SELECT name FROM categories")
    assert_equal 0, @target.select_value("SELECT count(*) FROM posts")
  end

  test "refuses migration mismatch and unsafe source permissions" do
    SQLite3::Database.open(@source) { |db| db.execute("DELETE FROM schema_migrations WHERE version = (SELECT max(version) FROM schema_migrations)") }
    error = assert_raises(Board::SqliteTransfer::Error) { Board::SqliteTransfer.new(source: @source, target: @target).run! }
    assert_match(/migration versions differ/, error.message)
    assert_equal 0, @target.select_value("SELECT count(*) FROM members")
    File.chmod(0o644, @source)
    assert_raises(Board::SqliteTransfer::Error) { Board::SqliteTransfer.new(source: @source, target: @target).run! }
  end

  test "rolls back copied rows and sequence restarts on a late failure" do
    failing = Class.new(Board::SqliteTransfer) do
      private

      def restart_sequence!(table)
        super
        raise Error, "Injected failure." if table == "posts"
      end
    end
    seq = @target.select_value("SELECT pg_get_serial_sequence('posts', 'id')")
    before = @target.select_rows("SELECT last_value, is_called FROM #{seq}")
    assert_raises(Board::SqliteTransfer::Error) { failing.new(source: @source, target: @target).run! }
    assert_equal 0, @target.select_value("SELECT count(*) FROM members")
    assert_equal 0, @target.select_value("SELECT count(*) FROM post_search_index")
    assert_equal before, @target.select_rows("SELECT last_value, is_called FROM #{seq}")
  end
end
