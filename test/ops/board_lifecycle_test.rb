require "test_helper"
require_relative "../../ops/board/lifecycle"

class BoardLifecycleTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("board-lifecycle"))
    @site = Board::Instance.new(@root.join("board"))
    @versions = Rails.root.glob("db/migrate/*.rb").map { |file| file.basename.to_s.split("_").first }.sort
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a failed install can be retried and an existing board cannot be replaced" do
    assert_raises(RuntimeError) { @site.install! { raise "seed failure" } }
    assert_empty @root.children
    assert_raises(RuntimeError) { @site.install! { |site| seed_versions(site, @versions.drop(1)) } }
    assert_empty @root.children
    key = @site.install! do |candidate|
      assert_not @site.dir.exist?
      seed_versions(candidate, @versions)
      candidate.secret("rails", 64)
    end
    assert_raises(Errno::EEXIST) { @site.install! { flunk } }
    assert_equal key, @site.secret("rails", 64)
    assert_equal [@site.dir], @root.children
  end

  test "the installer never replaces a competing installation" do
    assert_raises(Errno::EEXIST) do
      @site.install! do |candidate|
        seed_versions(candidate, @versions)
        @site.provision!
      end
    end
    assert @site.key("rails").file?
    assert_not @site.database.exist?
  end

  test "reject missing, pending, diverged and newer schemas before serving" do
    @site.provision!
    assert_raises(RuntimeError) { @site.check_schema! }
    assert_not @site.database.exist?
    seed_versions(@site, @versions[0...-1])
    assert_match(/Pending/, assert_raises(RuntimeError) { @site.check_schema! }.message)
    @site.check_schema!(upgrade: true)
    [@versions + ["99999999999999"], @versions.drop(1), []].each do |versions|
      seed_versions(@site, versions)
      [true, false].each do |mode|
        assert_raises(RuntimeError) { @site.check_schema!(upgrade: mode) }
      end
    end
  end

  test "migration excludes other operations but serving allows online backups" do
    @site.provision!
    first = @site.operation_lock
    second = @site.operation_lock
    assert_raises(RuntimeError) { @site.operation_lock(exclusive: true) }
    first.close
    assert_raises(RuntimeError) { @site.operation_lock(exclusive: true) }
    second.close
    migration = @site.operation_lock(exclusive: true)
    assert_raises(RuntimeError) { @site.operation_lock }
    assert_raises(RuntimeError) { @site.operation_lock(exclusive: true) }
  ensure
    migration&.close
  end

  private

  def seed_versions(site, versions)
    SQLite3::Database.open(site.database.to_s) do |db|
      db.execute("CREATE TABLE IF NOT EXISTS schema_migrations(version TEXT PRIMARY KEY)")
      db.execute("DELETE FROM schema_migrations")
      versions.each { |version| db.execute("INSERT INTO schema_migrations VALUES (?)", [version]) }
    end
  end
end
