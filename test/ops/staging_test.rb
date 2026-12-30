require "test_helper"
require_relative "../../ops/staging/gate"
require_relative "../../ops/staging/mailbox"
require_relative "../../ops/staging/snapshot"

class StagingTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("rubyboard-stage-test-"))
    @stage = Staging::Instance.new(@root.join("site"))
    @stage.provision!
  end

  teardown do
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "only local TLS with the right host and gate password reaches the app" do
    gate = Staging::Gate.new(lambda { |env|
      assert env["rubyboard.staging"]
      refute env.key?("HTTP_AUTHORIZATION")
      [200, { "cache-control" => "public" }, []]
    }, @stage)
    request = {
      "REMOTE_ADDR" => "127.0.0.1", "HTTPS" => "https", "HTTP_HOST" => "127.0.0.1:#{@stage.port}",
      "HTTP_AUTHORIZATION" => "Basic " + Base64.strict_encode64("pilot:#{@stage.secret('gate', 24)}")
    }
    { "REMOTE_ADDR" => "192.0.2.1", "HTTPS" => "off", "HTTP_HOST" => "other.example.test",
      "HTTP_X_FORWARDED_PROTO" => "https", "HTTP_FORWARDED" => "for=127.0.0.1" }.each do |k, v|
      assert_equal 403, gate.call(request.merge(k => v)).first
    end
    [nil, "Basic wrong"].each do |auth|
      assert_equal 401, gate.call(request.merge("HTTP_AUTHORIZATION" => auth)).first
    end
    status, headers = gate.call(request)
    assert_equal 200, status
    assert_equal "no-store", headers["cache-control"]
  end

  test "the mailbox rejects extra and external recipients before writing" do
    inbox = Staging::Mailbox.new(folder: @stage.mailbox)
    message = Mail.new(from: "test@example.test", to: "other@example.invalid", body: "A private link")
    assert_raises(ArgumentError) { inbox.deliver!(message) }
    message.to = "pilot@example.test"
    message.bcc = "second@example.test"
    assert_raises(ArgumentError) { inbox.deliver!(message) }
    assert_empty @stage.mailbox.children
    message.bcc = nil
    inbox.deliver!(message)
    path = @stage.mailbox.children.sole
    assert_equal 0o600, path.stat.mode & 0o777
    assert_equal "A private link", Mail.read(path.to_s).body.decoded
  end

  test "stage initialization is exclusive and key permissions are checked" do
    assert_raises(Errno::EEXIST) { @stage.provision! }
    @stage.key("backup").chmod(0o644)
    assert_raises(RuntimeError) { Staging::Snapshot.new(@stage) }
  end

  test "staging rejects a production database connection before activation" do
    before = ENV["RUBYBOARD_DATABASE_URL"]
    ENV["RUBYBOARD_DATABASE_URL"] = "postgresql:///fictional_board"
    error = assert_raises(RuntimeError) { @stage.activate! }
    assert_includes error.message, "external database override"
  ensure
    ENV["RUBYBOARD_DATABASE_URL"] = before
  end

  test "staging only snapshots an isolated database under a private gate" do
    create_database
    File.link(@stage.database, @root.join("other.sqlite3"))
    error = assert_raises(RuntimeError) { Staging::Snapshot.new(@stage) }
    assert_match(/Unsafe staging database path/, error.message)
    @root.join("other.sqlite3").unlink
    @stage.key("gate").unlink
    assert_raises(RuntimeError) { Staging::Snapshot.new(@stage) }
  end

  test "backup excludes mail, preserves binary data and revokes old credentials" do
    create_database
    secret = SecureRandom.hex(16)
    @stage.mailbox.join("private.eml").write(secret)
    file = @stage.dir.join("files/binary.dat")
    file.binwrite(SecureRandom.random_bytes(140_000))
    backup = Staging::Snapshot.new(@stage)
    snapshot = backup.create
    refute_includes snapshot.binread, file.binread.byteslice(0, 100)
    assert_raises(RuntimeError) { backup.restore(snapshot, @stage) }
    recovered = Staging::Instance.new(@root.join("copy"))
    backup.restore(snapshot, recovered)
    assert_empty recovered.mailbox.children
    assert_equal file.binread, recovered.dir.join("files/binary.dat").binread
    assert_equal @stage.secret("rails", 64), recovered.secret("rails", 64)
    refute_equal @stage.secret("backup", 32), recovered.secret("backup", 32)
    SQLite3::Database.open(recovered.database.to_s, readonly: true) do |db|
      assert_equal 0, db.get_first_value("SELECT COUNT(*) FROM sessions")
      assert_equal 0, db.get_first_value("SELECT COUNT(*) FROM invitations")
      assert_equal [nil, nil, "[]"], db.get_first_row("SELECT * FROM members")
      held = db.execute("SELECT released_at, review_generation FROM imported_mail_files")
      assert_equal 2, held.size
      assert held.all? { |released, generation| released.nil? && generation&.match?(/\A[0-9a-f]{32}\z/) && generation != "0" * 32 }
      draft_files = db.execute("SELECT released_at, review_generation FROM draft_files")
      assert_equal 2, draft_files.size
      assert draft_files.all? { |released, generation| released.nil? && generation&.match?(/\A[0-9a-f]{32}\z/) && generation != "0" * 32 }
      refute_equal held.first.last, draft_files.first.last
      assert_equal [nil, nil, "active"], db.get_first_row("SELECT claim_digest, claim_expires_at, status FROM archive_identities")
    end
  end

  test "a mismatched Rails key or changed tag fails before creating a target" do
    create_database
    backup = Staging::Snapshot.new(@stage)
    snapshot = backup.create
    target = Staging::Instance.new(@root.join("copy"))
    @stage.key("rails").write(SecureRandom.hex(64))
    assert_raises(RuntimeError) { Staging::Snapshot.new(@stage).restore(snapshot, target) }
    refute target.dir.exist?
    bytes = snapshot.binread
    bytes.setbyte(-1, bytes.getbyte(-1) ^ 1)
    snapshot.binwrite(bytes)
    assert_raises(RuntimeError) { backup.restore(snapshot, target) }
    refute target.dir.exist?
  end

  test "links to keys cannot enter a backup through storage" do
    create_database
    File.symlink(@stage.key("rails"), @stage.dir.join("files/link"))
    assert_raises(RuntimeError) { Staging::Snapshot.new(@stage).create }
    assert_empty @stage.dir.join("backups").children
  end

  private

  def create_database
    SQLite3::Database.open(@stage.database.to_s) do |db|
      db.execute_batch(<<~SQL)
        CREATE TABLE schema_migrations(version TEXT);
        CREATE TABLE sessions(id INTEGER);
        CREATE TABLE invitations(id INTEGER);
        CREATE TABLE members(reset_nonce TEXT, pending_challenge_digest TEXT, otp_recovery_digests TEXT);
        CREATE TABLE imported_mail_files(released_at TEXT, review_generation TEXT);
        INSERT INTO imported_mail_files VALUES('2026-12-01', NULL), (NULL, '00000000000000000000000000000000');
        CREATE TABLE draft_files(released_at TEXT, review_generation TEXT);
        INSERT INTO draft_files VALUES('2026-12-01', NULL), (NULL, '00000000000000000000000000000000');
        CREATE TABLE archive_identities(claim_digest TEXT, claim_expires_at TEXT, status TEXT);
        INSERT INTO archive_identities VALUES('pending', '2030-01-01', 'active');
        INSERT INTO sessions VALUES(1);
        INSERT INTO invitations VALUES(1);
        INSERT INTO members VALUES('reset', 'challenge', '["used"]');
      SQL
    end
  end
end
