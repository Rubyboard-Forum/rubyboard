#!/usr/bin/env ruby
# Use only a local disposable MariaDB socket and known synthetic stock schema
# definitions. No source rows are copied or read.
# DISPOSABLE_TEST=yes TEMPLATE_PREFIX=qa123phpbb_ PREFIX=phpbbdraftretabc123_ ruby test/ops/phpbb_draft_return.rb phpbb33
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/source"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/native_draft_links"
require_relative "../../lib/board_move/native_history"

PROFILE_SUFFIX = { "phpbb30" => "p30", "phpbb31" => "p31", "phpbb32" => "p32", "phpbb33" => "phpbb" }.freeze
abort "Choose a disposable phpBB lab" unless ENV["DISPOSABLE_TEST"] == "yes" && ARGV.one? && PROFILE_SUFFIX.key?(ARGV.first)
engine = ARGV.first
prefix, socket = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET")
template = ENV.fetch("TEMPLATE_PREFIX")
abort "Use a fresh phpbbdraftret prefix and local socket" unless /\Aphpbbdraftret[a-f0-9]{6,16}_\z/.match?(prefix) &&
  /\Aqa[0-9]{1,14}#{PROFILE_SUFFIX.fetch(engine)}_\z/.match?(template) && socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?

class DraftReturnPackage
  attr_reader :rows, :history_key

  def initialize(cipher)
    @history_key, @rows = cipher, []
  end

  def add(kind, **fields)
    raise "Unexpected return record" unless kind == "mail_draft" && fields.keys.all?(String)
    @rows << BoardMove::MailDraft.validate!(fields.merge("type" => kind))
  end
end

# Record the exact protected write arguments while still exercising the real
# NativeHistoryStore, cipher, stream validators and return decoder.
class RecordingDraftHistory
  attr_reader :saved

  def initialize(history)
    @history, @saved = history, []
  end

  def prepared? = @history.prepared?

  def save_draft(**attributes)
    @saved << attributes
    @history.save_draft(**attributes)
  end
end

def invalid!(reason)
  yield
  raise reason
rescue BoardMove::Invalid
  nil
end

created = []
begin
  tables = %w[users drafts privmsgs privmsgs_to]
  tables.each do |name|
    db.query("CREATE TABLE {prefix}#{name} LIKE #{template}#{name}")
    created << name
  end
  db.require_transactional!(tables)
  Dir.mktmpdir("phpbb-draft-return") do |dir|
    key = File.join(File.realpath(dir), "history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key
    cipher = BoardMove::HistoryCipher.load!
    BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
    created << BoardMove::NativeHistoryStore::TABLE
    db = BoardTransfer::Database.new(connection, prefix)
    stamp = Time.now.to_i - 60
    accounts = BoardMove::NativeAccounts.new(db, engine, SecureRandom.hex(16))
    %w[Reserved Writer Direct Blind Sender Replacement].each_with_index do |name, index|
      accounts.add("id" => 70 + index, "name" => name, "time" => stamp - 100, "status" => "member")
    end
    accounts.register_guest(77)
    writer, direct, blind, sender, replacement = accounts.ids.values_at(71, 72, 73, 74, 75)
    members = [writer, direct, blind, sender, replacement].to_set
    raise "Reserved anonymous identity reused" unless members.all? { |id| id > 1 }
    issues = []
    issue = lambda do |kind, id, reason|
      raise "Sensitive details in warning" if reason.match?(/Secret|Writer|Direct|Blind|Sender|Replacement/)
      issues << [kind, id, reason]
    end
    links = -> { BoardMove::NativeDraftLinks.new(db, engine, issue: issue) }
    package = DraftReturnPackage.new(cipher)
    draft = BoardMove::MailDraft.validate!({ "type" => "mail_draft", "id" => 91, "member" => 71,
      "time" => stamp, "subject" => "Secret draft subject café", "body" => "Secret [b]private[/b]\n& <film> 😀",
      "to" => [72], "bcc" => [73], "reply_type" => "message", "reply" => 30, "imported_until" => stamp + 7200 })
    letter = BoardMove::MailItem.expand("type" => "message", "id" => 30, "time" => stamp - 10,
      "body" => "Original [b]note[/b] & text", "sender" => 74, "recipient" => 71, "read" => false, "subject" => "Previous")
    mapped = BoardMove::MailItem.remap(letter) { |id| accounts.ids.fetch(id) }
    native = BoardMove::MailItem.adapter(db, engine)
    fingerprints = lambda do |names|
      names.map { |name| Digest::SHA256.hexdigest(Marshal.dump(db.query("SELECT * FROM {prefix}#{name} ORDER BY 1,2").rows)) }
    end
    mailbox = -> { fingerprints.call(%w[users privmsgs privmsgs_to]) }
    sealed_rows = -> { db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows }
    source = BoardTransfer::Source.new(db, engine)
    recover = lambda do |include_ids = members|
      issues.clear
      out = DraftReturnPackage.new(cipher)
      history = BoardMove::NativeHistory.new(db, engine, out)
      history.export(members: include_ids, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
      input = links.call
      input.watch_replies(include_ids, history: history)
      native.read(members: include_ids, plain: source.method(:plain_text), decode: source.method(:decode), issue: issue) do |row|
        input.observe(row, BoardMove::MailItem.direct?(row) ? "message" : "mail_item", native)
      end
      input.export(out, include_ids, history: history)
      out.rows.sort_by { |row| row.fetch("id") }
    end
    without_metadata = lambda do |row|
      row.except("reply", "reply_type", "imported_until").merge("to" => [], "bcc" => [])
    end
    message_id = nil
    db.snapshot(write: true, commit: true) do
      native.write(mapped, issue: issue, subject: "Previous") { |id| message_id = id }
      raise "Incoming letter fixture missing" unless message_id
    end
    baseline = mailbox.call
    ENV["PRESERVE_DRAFTS"] = "no"
    db.snapshot(write: true) do
      target = links.call
      target.prepare(draft, Set.new)
      target.delivered(letter, message_id, mapped: mapped)
      raise "Default native draft did not write" unless target.write(draft, accounts) == writer
      native_id = db.query("SELECT draft_id FROM {prefix}drafts").rows.dig(0, 0)
      expected = without_metadata.call(draft.merge("id" => native_id, "member" => writer))
      raise "Default write/read preserved unsupported metadata" unless recover.call == [expected]
      raise "Draft wrote a letter or changed account state" unless mailbox.call == baseline
    end

    ENV["PRESERVE_DRAFTS"] = "yes"
    before = fingerprints.call(%w[drafts])
    invalid!("Unprepared history accepted") { links.call.write(draft, accounts) }
    invalid!("Guest participant accepted") { links.call.write(draft.merge("to" => [77]), accounts) }
    invalid!("Invalid deadline accepted") { links.call.write(draft.merge("imported_until" => stamp + 181 * 86_400), accounts) }
    [draft.merge("time" => stamp + 3600), draft.merge("imported_until" => stamp + 1)].each do |bad|
      issues.clear
      raise "Expired/future draft accepted" if links.call.write(bad, accounts) || issues.empty?
    end
    raise "Invalid draft writes changed native content" unless before == fingerprints.call(%w[drafts]) && mailbox.call == baseline

    # Seed an already-expired, otherwise valid record directly. The ordinary
    # writer above refuses to create expired drafts in the first place.
    db.snapshot(write: true) do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      archive = BoardMove::PhpbbDraftAddresses.new(db, engine, BoardMove::MailDraft.adapter(db, engine), issue: issue)
      expired = draft.except("reply", "reply_type").merge("imported_until" => stamp + 1)
      archive.save(BoardMove::MailDraft.remap(expired) { |id| accounts.ids.fetch(id) }, history)
      history.finish
      raise "Expired fixture missing" unless db.query("SELECT COUNT(*) FROM {prefix}drafts").rows == [[1]]
      db.update("users", "user_id", blind, username: "Changed", username_clean: "changed")
      raise "A rename renewed expired writing" unless recover.call.empty? && issues.any?
      raise "Excluded recipient renewed expired writing" unless recover.call(members - [blind]).empty?
      ENV["PRESERVE_DRAFTS"] = "no"
      raise "Disabling address recovery renewed expired writing" unless recover.call.empty?
      ENV["PRESERVE_DRAFTS"] = "yes"
    end

    retained_attributes = nil
    db.snapshot(write: true, commit: true) do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      recorded = RecordingDraftHistory.new(history)
      target = links.call
      required = Set.new
      target.prepare(draft, required)
      raise "Missing required draft participants" unless required == Set[72, 73]
      target.delivered(letter, message_id, mapped: mapped)
      issues.clear
      raise "Protected draft write did not retain owner" unless target.write(draft, accounts, history: recorded) == writer
      raise "Draft sent a letter or changed account state" unless mailbox.call == baseline
      raise "Expected one protected envelope" unless recorded.saved.one?
      retained_attributes = recorded.saved.first
      serialized = JSON.generate(retained_attributes)
      raise "Duplicate draft text stored in protected metadata" if serialized.include?(draft["subject"]) || serialized.include?("Secret [b]private")
      history.finish
    end
    native_drafts = db.query("SELECT draft_id,user_id,topic_id,forum_id,save_time FROM {prefix}drafts").rows
    raise "Protected drafts missing native editor state" unless native_drafts.one?
    draft_id, owner, topic, forum, save_time = native_drafts.first
    raise "Wrong native draft destination" unless [owner, topic, forum, save_time] == [writer, 0, 0, stamp]
    original = draft.merge("id" => draft_id, "member" => writer, "to" => [direct], "bcc" => [blind], "reply" => message_id)
    plain = without_metadata.call(original)
    limited = plain.merge("imported_until" => original.fetch("imported_until"))
    unlinked = original.except("reply", "reply_type")
    sealed = sealed_rows.call
    raise "No encrypted protected metadata" unless sealed.length > 1
    raise "Protected draft metadata exposed" if sealed.flatten.any? { |entry| entry.is_a?(String) && entry.include?("Secret") }
    db.snapshot do
      raise "Protected draft return lost exact metadata" unless recover.call == [original]
      ENV["PRESERVE_DRAFTS"] = "no"
      raise "Opt-out read restored addresses or lost the expiry" unless recover.call == [limited]
      ENV["PRESERVE_DRAFTS"] = "yes"
    end

    # Changed current text, revision, owner or native draft type wins over
    # historical metadata. The archive is never an alternate draft source.
    edited_body = %w[phpbb32 phpbb33].include?(engine) ? "<t>Edited body &amp; current text</t>" : "Edited body &amp; current text"
    [
      [{ save_time: stamp + 1 }, plain.merge("time" => stamp + 1)],
      [{ draft_subject: "Edited subject" }, plain.merge("subject" => "Edited subject")],
      [{ draft_subject: draft.fetch("subject").sub("S", "&#83;") }, plain],
      [{ draft_message: edited_body }, plain.merge("body" => "Edited body & current text")],
      [{ user_id: replacement }, plain.merge("member" => replacement)]
    ].each do |changes, expected|
      db.snapshot(write: true) do
        db.update("drafts", "draft_id", draft_id, changes)
        raise "Edited native draft lost or acquired stale metadata" unless recover.call == [expected] && issues.any?
      end
    end
    db.snapshot(write: true) do
      db.update("drafts", "draft_id", draft_id, forum_id: 7, topic_id: 8)
      raise "Forum draft resurrected as private mail" unless recover.call.empty?
    end
    db.snapshot(write: true) do
      db.query("DELETE FROM {prefix}drafts WHERE draft_id=#{draft_id}")
      raise "Deleted native draft resurrected" unless recover.call.empty?
    end
    db.snapshot(write: true) do
      current = db.query("SELECT user_id,save_time,draft_subject,draft_message FROM {prefix}drafts WHERE draft_id=#{draft_id}").rows.fetch(0)
      duplicate = db.insert("drafts", user_id: current[0], save_time: current[1], draft_subject: current[2], draft_message: current[3], topic_id: 0, forum_id: 0)
      raise "Metadata copied into distinct native draft" unless recover.call == [original, plain.merge("id" => duplicate)].sort_by { |row| row["id"] }
    end

    # The native IDs of the owner and intended recipients must still refer
    # to the same accounts. An unavailable address does not remove text.
    [writer, direct, blind].each do |member|
      db.snapshot(write: true) do
        db.update("users", "user_id", member, user_regdate: stamp)
        raise "Reused participant received stale draft metadata" unless recover.call == [limited] && issues.any?
      end
      db.snapshot(write: true) do
        db.update("users", "user_id", member, username: "Reused#{member}", username_clean: "reused#{member}")
        raise "Renamed participant received stale draft metadata" unless recover.call == [limited] && issues.any?
      end
    end
    [direct, blind].each do |member|
      db.snapshot do
        raise "Unavailable recipient retained or editable text lost" unless recover.call(members - [member]) == [limited]
      end
    end
    db.snapshot do
      raise "Excluded owner resurrected from archive" unless recover.call(members - [writer]).empty?
    end

    # Reply metadata requires the actual retained incoming copy. It can be
    # dropped independently of the verified intended addresses and expiry.
    [
      -> { db.update("privmsgs", "msg_id", message_id, message_subject: "Edited letter") },
      -> { db.update("privmsgs", "msg_id", message_id, message_text: %w[phpbb32 phpbb33].include?(engine) ? "<t>Edited letter text</t>" : "Edited letter text") },
      -> { db.query("UPDATE {prefix}privmsgs_to SET pm_deleted=1 WHERE msg_id=#{message_id} AND user_id=#{writer}") },
      -> { db.query("UPDATE {prefix}privmsgs_to SET folder_id=-3 WHERE msg_id=#{message_id} AND user_id=#{writer}") },
      -> { db.update("users", "user_id", sender, user_regdate: stamp) }
    ].each do |change|
      db.snapshot(write: true) do
        change.call
        raise "Changed incoming copy retained a stale reply link" unless recover.call == [unlinked] && issues.any?
      end
    end
    db.snapshot(write: true) do
      db.query("UPDATE {prefix}privmsgs_to SET pm_unread=0 WHERE msg_id=#{message_id} AND user_id=#{writer}")
      raise "Reading incoming letter invalidated valid draft reply" unless recover.call == [original]
    end

    db.snapshot(write: true) do
      db.query("DELETE FROM {prefix}privmsgs_to WHERE msg_id=#{message_id} AND user_id=#{sender} AND folder_id=-1")
      raise "Sender deleting their own copy invalidated retained incoming reply" unless recover.call == [original.merge("reply_type" => "mail_item")]
    end

    # Two individually valid archive items from separate origins may refer
    # to one native draft. Neither is authoritative in that ambiguity.
    db.snapshot(write: true) do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      shorter = stamp + 3600
      history.save_draft(**retained_attributes.merge(expires: shorter,
        row: retained_attributes.fetch(:row).merge("imported_until" => shorter)))
      history.finish
      raise "Ambiguous address selected or earlier cutoff lost" unless recover.call == [limited.merge("imported_until" => shorter)] && issues.any?
    end

    db.snapshot(write: true) do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      invalid!("Malformed protected address envelope accepted") do
        history.save_draft(**retained_attributes.merge(row: retained_attributes.fetch(:row).merge("to" => [direct, blind])))
      end
    end
    db.snapshot(write: true) do
      db.query("UPDATE {prefix}rubyboard_history SET entry='invalid protected envelope' WHERE seq=1")
      invalid!("Malformed protected history accepted") { recover.call }
    end
    raise "Read-only recovery changed archive" unless sealed_rows.call == sealed && mailbox.call == baseline

    # Owner erasure removes only sealed metadata, leaving both native draft
    # rows editable and preserving another owner's protected metadata.
    other = draft.except("reply", "reply_type", "imported_until").merge("id" => 92, "member" => 72, "to" => [71], "bcc" => [],
      "subject" => "Another private draft", "body" => "Another unsent note")
    db.snapshot(write: true, commit: true) do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      target = links.call
      target.prepare(other, Set.new)
      raise "Other-owner protected draft omitted" unless target.write(other, accounts, history: history) == direct
      history.finish
    end
    other_id = db.query("SELECT draft_id FROM {prefix}drafts WHERE user_id=#{direct}").rows.dig(0, 0)
    other_expected = other.merge("id" => other_id, "member" => direct, "to" => [writer], "imported_until" => stamp + 180 * 86_400)
    current = db.snapshot { recover.call }
    raise "Other owner draft not independently recoverable" unless current == [original, other_expected].sort_by { |row| row["id"] }
    before_drafts, before_archive = fingerprints.call(%w[drafts]), sealed_rows.call
    store = -> { BoardMove::NativeHistoryStore.new(db, engine, cipher) }
    count, approval = store.call.remove_drafts(owner: writer)
    raise "Erasure trial omitted expected envelope" unless count.positive? && /\A[a-f0-9]{64}\z/.match?(approval)
    raise "Erasure trial changed either store" unless fingerprints.call(%w[drafts]) == before_drafts && sealed_rows.call == before_archive
    invalid!("Erasure approval accepted for another owner") { store.call.remove_drafts(owner: direct, apply: approval) }
    removed, = store.call.remove_drafts(owner: writer, apply: approval)
    raise "Wrong protected erasure count" unless removed == count
    raise "Native draft text or mail changed on metadata erasure" unless fingerprints.call(%w[drafts]) == before_drafts && mailbox.call == baseline
    raise "Wrong draft metadata erased" unless db.snapshot { recover.call } == [plain, other_expected].sort_by { |row| row["id"] }
    invalid!("Erased metadata still available") { store.call.remove_drafts(owner: writer) }
    puts "#{engine}: editable native draft and protected metadata return passed default opt-out, cutoff after rename, exclusion and ambiguity, identities, edits/deletion, reply copy checks, malformed history, owner-only metadata erasure and no new mail."
  end
ensure
  created.reverse_each { |name| db.query("DROP TABLE {prefix}#{name}") }
  connection.close
end
