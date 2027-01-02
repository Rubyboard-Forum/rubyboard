require "test_helper"
require_relative "../../ops/board/snapshot"
require_relative "../../ops/staging/snapshot"

class BoardSnapshotTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("rubyboard-recovery-"))
    @site = Board::Instance.new(@root.join("site")).provision!
    @target = Board::Instance.new(@root.join("recovered"))
  end

  teardown do
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "provisioning is exclusive and uses private, separate keys" do
    assert_raises(ArgumentError) { Board::Instance.new("relative") }
    assert_raises(Errno::EEXIST) { @site.provision! }
    assert_raises(RuntimeError) { Board::Instance.new(@site.dir.join("files/sub")).provision! }
    assert_equal 0o700, @site.dir.stat.mode & 0o777
    assert_equal 0o600, @site.key("rails").stat.mode & 0o777
    assert_equal 128, @site.secret("rails", 64).length
    assert_equal 64, @site.secret("backup", 32).length
    assert_raises(RuntimeError) { Board::Snapshot.new(@site).create }
    @site.key("backup").chmod(0o644)
    assert_raises(RuntimeError) { Board::Snapshot.new(@site) }
  end

  test "restore from keys alone preserves media, rotates the backup key and clears delivery and sign-ins" do
    fixture_db
    bytes = SecureRandom.random_bytes(140_000)
    @site.dir.join("files/check.bin").binwrite(bytes)
    @site.dir.join("unrelated.log").write("local only")
    snapshot = Board::Snapshot.new(@site).create
    assert_equal 0o600, snapshot.stat.mode & 0o777
    assert_not_includes snapshot.binread, bytes.byteslice(0, 100)
    assert_not_includes snapshot.binread, "private image"
    recovery = Board::Instance.new(@root.join("keys-only"))
    recovery.dir.mkdir(0o700)
    FileUtils.cp_r(@site.dir.join("keys"), recovery.dir, preserve: true)
    backup = Board::Snapshot.new(recovery)
    assert_raises(RuntimeError) { backup.restore(snapshot, @site) }
    backup.restore(snapshot, @target)
    assert_equal @site.secret("rails", 64), @target.secret("rails", 64)
    refute_equal @site.secret("backup", 32), @target.secret("backup", 32)
    assert_equal bytes, @target.dir.join("files/check.bin").binread
    refute @target.dir.join("unrelated.log").exist?
    refute @target.dir.join("pending.sqlite3").exist?
    assert_equal "production", JSON.parse(@target.dir.join("settings.json").read)["environment"]
    SQLite3::Database.open(@target.database.to_s, readonly: true) do |db|
      %w[owner_setups sessions invitations invitation_codes].each do |table|
        assert_equal 0, db.get_first_value("SELECT COUNT(*) FROM #{table}")
      end
      assert_equal [nil, nil, "[]"], db.get_first_row("SELECT * FROM members")
      assert_equal [[1, nil, nil, nil], [2, nil, nil, "2026-12-20"]],
        db.execute("SELECT member_id, claim_digest, claim_expires_at, claimed_at FROM archive_identities ORDER BY member_id")
      assert_equal "private image", db.get_first_value("SELECT image FROM post_images")
      assert_equal ["off", nil, 0, nil, nil, 9], db.get_first_row(
        "SELECT frequency,due_at,failures,batch_end,lease,through_id FROM alert_mails WHERE member_id=2")
      assert_equal "2026-01-01", db.get_first_value("SELECT bounced_at FROM alert_mails WHERE member_id=3")
      refute_equal "old", db.get_first_value("SELECT nonce FROM alert_mails WHERE member_id=2")
    end
    SQLite3::Database.open(@site.database.to_s, readonly: true) do |db|
      assert_equal 1, db.get_first_value("SELECT COUNT(*) FROM sessions")
      assert_equal "pending", db.get_first_value("SELECT claim_digest FROM archive_identities WHERE member_id=1")
      assert_equal "daily", db.get_first_value("SELECT frequency FROM alert_mails WHERE member_id=2")
    end
    assert_raises(RuntimeError) { backup.restore(snapshot, @target) }
    assert Board::Snapshot.new(@target).create.file?
  end

  test "a restored public registration mode stays closed until an owner reopens the board" do
    fixture_db
    SQLite3::Database.open(@site.database.to_s) do |db|
      db.execute("CREATE TABLE board_settings(public_indexing INTEGER)")
      db.execute("INSERT INTO board_settings VALUES(1)")
      db.execute("CREATE TABLE registration_settings(mode TEXT, daily_limit INTEGER)")
      db.execute("INSERT INTO registration_settings VALUES ('automatic', 5)")
    end
    backup = Board::Snapshot.new(@site)
    backup.restore(backup.create, @target)
    SQLite3::Database.open(@target.database.to_s, readonly: true) do |db|
      assert_equal ["closed", 5], db.get_first_row("SELECT * FROM registration_settings")
      assert_equal 0, db.get_first_value("SELECT public_indexing FROM board_settings")
    end
    SQLite3::Database.open(@site.database.to_s, readonly: true) do |db|
      assert_equal ["automatic", 5], db.get_first_row("SELECT * FROM registration_settings")
      assert_equal 1, db.get_first_value("SELECT public_indexing FROM board_settings")
    end
  end

  test "an incompatible restore leaves no database, files or keys at the destination" do
    fixture_db
    @site.dir.join("files/private.bin").write("protected")
    source = Board::Snapshot.new(@site)
    snapshot = source.create
    wrong_release = Board::Snapshot.new(@site)
    def wrong_release.policy = { "environment" => "different" }

    error = assert_raises(RuntimeError) { wrong_release.restore(snapshot, @target) }
    assert_equal "Incompatible snapshot.", error.message
    assert_equal [@site.dir], @root.children

    source.restore(snapshot, @target)
    assert_equal "protected", @target.dir.join("files/private.bin").read
  end

  test "a database failure after extraction never publishes the recovered keys" do
    fixture_db
    backup = Board::Snapshot.new(@site)
    snapshot = backup.create
    def backup.after_revoke(_db) = raise("simulated failure")

    error = assert_raises(RuntimeError) { backup.restore(snapshot, @target) }
    assert_equal "simulated failure", error.message
    assert_equal [@site.dir], @root.children
    assert_equal 1, SQLite3::Database.open(@site.database.to_s, readonly: true) { |db| db.get_first_value("SELECT COUNT(*) FROM sessions") }
  end

  test "an older archive identity table without claim columns survives restore" do
    fixture_db
    SQLite3::Database.open(@site.database.to_s) do |db|
      db.execute("ALTER TABLE archive_identities DROP COLUMN claim_digest")
      db.execute("ALTER TABLE archive_identities DROP COLUMN claim_expires_at")
    end
    backup = Board::Snapshot.new(@site)
    backup.restore(backup.create, @target)
    SQLite3::Database.open(@target.database.to_s, readonly: true) do |db|
      assert_equal 2, db.get_first_value("SELECT COUNT(*) FROM archive_identities")
    end
  end

  test "restore re-holds original draft files and replaces previous review generations" do
    fixture_db
    SQLite3::Database.open(@site.database.to_s) do |db|
      db.execute_batch(<<~SQL)
        CREATE TABLE draft_files(released_at TEXT, review_generation TEXT);
        INSERT INTO draft_files VALUES('2026-12-01', NULL), (NULL, '00000000000000000000000000000000');
      SQL
    end
    backup = Board::Snapshot.new(@site)
    backup.restore(backup.create, @target)
    SQLite3::Database.open(@target.database.to_s, readonly: true) do |db|
      files = db.execute("SELECT released_at, review_generation FROM draft_files")
      assert_equal 2, files.size
      assert files.all? { |released, generation| released.nil? && generation&.match?(/\A[0-9a-f]{32}\z/) && generation != "0" * 32 }
    end
    SQLite3::Database.open(@site.database.to_s, readonly: true) do |db|
      assert_equal [["2026-12-01", nil], [nil, "0" * 32]], db.execute("SELECT released_at, review_generation FROM draft_files")
    end
  end

  test "wrong keys, corrupt snapshots and rehearsal headers fail before target creation" do
    fixture_db
    backup = Board::Snapshot.new(@site)
    snapshot = backup.create
    wrong = Board::Instance.new(@root.join("other")).provision!
    assert_raises(RuntimeError) { Board::Snapshot.new(wrong).restore(snapshot, @target) }
    refute @target.dir.exist?
    bytes = snapshot.binread
    snapshot.binwrite(Staging::Snapshot::MAGIC + bytes.delete_prefix(Board::Snapshot::MAGIC))
    assert_raises(RuntimeError) { backup.restore(snapshot, @target) }
    refute @target.dir.exist?
    bytes.setbyte(-1, bytes.getbyte(-1) ^ 1)
    snapshot.binwrite(bytes)
    assert_raises(RuntimeError) { backup.restore(snapshot, @target) }
    refute @target.dir.exist?
  end

  test "linked paths cannot import unrelated data or expose production keys" do
    fixture_db
    backup = Board::Snapshot.new(@site)
    File.link(@site.key("backup"), @site.dir.join("files/linked"))
    assert_raises(RuntimeError) { backup.create }
    assert_empty @site.dir.join("backups").children
    File.symlink(@site.dir, @target.dir)
    assert_raises(RuntimeError) { @target.check_directory! }
  end

  private

  def fixture_db
    SQLite3::Database.open(@site.database.to_s) do |db|
      db.execute_batch(<<~SQL)
        PRAGMA journal_mode = WAL;
        CREATE TABLE schema_migrations(version TEXT);
        INSERT INTO schema_migrations VALUES('20261219000100');
        CREATE TABLE sessions(id INTEGER);
        CREATE TABLE invitations(id INTEGER);
        CREATE TABLE invitation_codes(id INTEGER);
        CREATE TABLE owner_setups(id INTEGER);
        CREATE TABLE members(reset_nonce TEXT, pending_challenge_digest TEXT, otp_recovery_digests TEXT);
        CREATE TABLE archive_identities(member_id INTEGER, claim_digest TEXT, claim_expires_at TEXT, claimed_at TEXT);
        INSERT INTO archive_identities VALUES(1, 'pending', '2030-01-01', NULL);
        INSERT INTO archive_identities VALUES(2, NULL, NULL, '2026-12-20');
        CREATE TABLE post_images(image BLOB);
        CREATE TABLE alerts(id INTEGER PRIMARY KEY, member_id INTEGER);
        CREATE TABLE alert_mails(member_id INTEGER, frequency TEXT, nonce TEXT, due_at TEXT,
          failures INTEGER, batch_end INTEGER, lease TEXT, through_id INTEGER, bounced_at TEXT);
        INSERT INTO sessions VALUES(1);
        INSERT INTO invitations VALUES(1);
        INSERT INTO invitation_codes VALUES(1);
        INSERT INTO owner_setups VALUES(1);
        INSERT INTO members VALUES('reset', 'challenge', '["used"]');
        INSERT INTO alerts VALUES(9,2);
        INSERT INTO alert_mails VALUES(2, 'daily', 'old', '2026-12-18', 2, 8, 'pending', 3, NULL);
        INSERT INTO alert_mails VALUES(3, 'off', 'old', NULL, 0, NULL, NULL, 0, '2026-01-01');
        INSERT INTO post_images VALUES('private image');
      SQL
    end
  end
end
