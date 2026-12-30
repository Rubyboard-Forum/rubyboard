#!/usr/bin/env ruby
# Export DB_SOCKET, DB_NAME and DB_USER for a socket-only disposable lab.
# TEMPLATE names a synthetic SMF 2.0 schema. Only empty table definitions are copied.
# DISPOSABLE_TEST=yes TEMPLATE=qa250s20_ PREFIX=unsent123abc_ ruby test/ops/unsent_archive.rb
require "tmpdir"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/native_accounts"
require_relative "../../lib/board_move/native_draft_links"
require_relative "../../lib/board_move/native_unsent_archive"
require_relative "../../lib/board_move/native_history"

abort "Use a disposable lab" unless ENV["DISPOSABLE_TEST"] == "yes"
prefix, socket, template = ENV.fetch("PREFIX"), ENV.fetch("DB_SOCKET"), ENV.fetch("TEMPLATE")
abort "Choose a fresh unsent prefix and synthetic SMF 2.0 schema" unless /\Aunsent[a-f0-9]{6,20}_\z/.match?(prefix) &&
  /\Aqa[0-9]+s20_\z/.match?(template) && socket.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use only a socket-only lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Prefix already used" unless db.table_names.empty?

class UnsentPackage
  attr_reader :rows, :history_key

  def initialize(cipher)
    @history_key, @rows = cipher, []
  end

  def add(kind, **fields)
    raise "Unexpected return record" unless kind == "mail_draft" && fields.keys.all?(String) && !fields.key?("type")
    @rows << BoardMove::MailDraft.validate!(fields.merge("type" => kind))
  end
end

def invalid!(reason)
  yield
  raise reason
rescue BoardMove::Invalid
  nil
end

engine = "smf20"
created = []
begin
  tables = %w[members personal_messages pm_recipients]
  tables.each do |name|
    db.query("CREATE TABLE {prefix}#{name} LIKE #{template}#{name}")
    created << name
  end
  db.require_transactional!(tables)
  Dir.mktmpdir("unsent") do |dir|
    key = File.join(File.realpath(dir), "history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key
    cipher = BoardMove::HistoryCipher.load!
    BoardMove::NativeHistoryStore.new(db, engine, cipher).prepare!
    created << BoardMove::NativeHistoryStore::TABLE
    db = BoardTransfer::Database.new(connection, prefix)
    stamp = Time.now.to_i - 60
    accounts = BoardMove::NativeAccounts.new(db, engine, SecureRandom.hex(16))
    %w[Writer Direct Blind Sender].each_with_index do |name, index|
      accounts.add("id" => 71 + index, "name" => name, "time" => stamp - 100)
    end
    accounts.register_guest(77)
    writer, direct, blind, sender = accounts.ids.values_at(71, 72, 73, 74)
    members = accounts.ids.values.to_set
    issues = []
    issue = lambda do |kind, id, reason|
      raise "Sensitive details in warning" if reason.match?(/Secret|Writer|Direct|Blind|Sender/)
      issues << [kind, id, reason]
    end
    links = -> { BoardMove::NativeDraftLinks.new(db, engine, issue: issue) }
    package = UnsentPackage.new(cipher)
    archive = BoardMove::NativeUnsentArchive
    draft = { "type" => "mail_draft", "id" => 91, "member" => 71, "time" => stamp, "subject" => "Secret café",
      "body" => "Secret [b]private[/b]\n& <film>", "to" => [72], "bcc" => [73], "reply_type" => "message",
      "reply" => 30, "imported_until" => stamp + 7200 }
    letter = BoardMove::MailItem.expand("type" => "message", "id" => 30, "time" => stamp - 10,
      "body" => "Original [b]note[/b] & text", "sender" => 74, "recipient" => 71, "read" => false)
    mapped = BoardMove::MailItem.remap(letter) { |id| accounts.ids.fetch(id) }
    native = BoardMove::MailItem.adapter(db, engine)
    fingerprints = lambda do
      tables.map { |name| Digest::SHA256.hexdigest(JSON.generate(db.query("SELECT * FROM {prefix}#{name} ORDER BY 1").rows)) }
    end
    source = BoardTransfer::Source.new(db, engine)
    recover = lambda do |include_ids = members|
      issues.clear
      out = UnsentPackage.new(cipher)
      history = BoardMove::NativeHistory.new(db, engine, out)
      history.export(members: include_ids, forums: Set.new, topics: Set.new, posts: Set.new, issue: issue)
      input = links.call
      input.watch_replies(include_ids, history: history)
      native.read(members: include_ids, plain: source.method(:plain_text), decode: source.method(:decode), issue: issue) do |row|
        input.observe(row, BoardMove::MailItem.direct?(row) ? "message" : "mail_item", native)
      end
      input.export(out, include_ids, history: history)
      out.rows
    end

    ENV["PRESERVE_DRAFTS"] = "no"
    raise "Unrequested storage" if links.call.write(draft, accounts) || issues.size != 1
    ENV["PRESERVE_DRAFTS"] = "yes"
    invalid!("Unprepared archive accepted") { links.call.write(draft, accounts) }
    invalid!("Guest participant accepted") { links.call.write(draft.merge("to" => [77]), accounts) }
    invalid!("Invalid deadline accepted") { links.call.write(draft.merge("imported_until" => stamp + 181 * 86_400), accounts) }
    [draft.merge("time" => stamp + 3600), draft.merge("imported_until" => stamp + 1)].each do |bad|
      issues.clear
      raise "Expired/future draft accepted" if links.call.write(bad, accounts) || issues.size != 1
    end

    message_id = nil
    db.snapshot(write: true, commit: true) do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      target = links.call
      required = Set.new
      target.prepare(draft, required)
      raise "Incomplete addresses" unless required == Set[72, 73]
      native.write(mapped, issue: issue, subject: "Previous") do |id|
        message_id = id
        target.delivered(letter, id, mapped: mapped)
      end
      baseline = fingerprints.call
      issues.clear
      raise "Wrong draft owner" unless target.write(draft, accounts, history: history) == writer
      raise "Missing retention notice" unless issues == [["mail_draft", 91, archive::RETAINED]]
      raise "Draft wrote to a native mailbox" unless baseline == fingerprints.call
      history.finish
    end
    sealed = db.query("SELECT entry FROM {prefix}rubyboard_history").rows
    raise "Private draft exposed" if sealed.flatten.any? { |entry| entry.include?("Secret") }
    original = draft.merge("id" => 1, "member" => writer, "to" => [direct], "bcc" => [blind], "reply" => message_id)
    unlinked = original.except("reply", "reply_type")
    db.snapshot do
      raise "Unsent draft changed on return" unless recover.call == [original] && issues.empty?
      ENV["PRESERVE_DRAFTS"] = "no"
      raise "Disabled return disclosed a draft" unless recover.call.empty? && issues.one?
      ENV["PRESERVE_DRAFTS"] = "yes"
    end
    [writer, direct, blind].each do |id|
      db.snapshot do
        raise "Excluded participant accepted" unless recover.call(members - [id]).empty? && issues.any? { |i| i.last == archive::CHANGED }
      end
      db.snapshot(write: true) do
        db.update("members", "id_member", id, date_registered: stamp)
        raise "Replacement participant accepted" unless recover.call.empty? && issues.any? { |i| i.last == archive::CHANGED }
      end
    end
    [
      -> { db.update("personal_messages", "id_pm", message_id, body: "Edited") },
      -> { db.update("pm_recipients", "id_pm", message_id, bcc: 1) },
      -> { db.update("pm_recipients", "id_pm", message_id, deleted: 1) },
      -> { db.update("members", "id_member", sender, member_name: "Replacement") },
      -> { db.update("pm_recipients", "id_pm", message_id, id_member: direct) }
    ].each do |change|
      db.snapshot(write: true) do
        change.call
        raise "Stale incoming copy retained" unless recover.call == [unlinked] && issues.any? { |i| i.last == archive::UNLINKED }
      end
    end
    db.snapshot(write: true) do
      db.update("pm_recipients", "id_pm", message_id, is_read: 1)
      db.update("personal_messages", "id_pm", message_id, deleted_by_sender: 1)
      raise "Incoming copy lost after reading" unless recover.call == [original.merge("reply_type" => "mail_item")] && issues.empty?
    end

    db.snapshot(write: true) do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      # Use the same authentic participant fingerprint as the live draft.
      head = nil
      BoardMove::NativeHistoryStore.new(db, engine, cipher).read do |entry|
        head = entry if entry["kind"] == "mail_draft_head"
      end
      old = unlinked.merge("time" => stamp - 1800, "imported_until" => stamp)
      history.save_draft(row: old, member: writer, signature: head.dig("data", "signature"), expires: stamp)
      history.finish
      raise "Expired archive draft returned" unless recover.call == [original] && issues.map(&:last) == [archive::EXPIRED]
    end

    # A second move can have the same draft ID. Preserve both, assign new
    # local IDs and discard a reply that never reached this writer's inbox.
    db.snapshot(write: true) do
      history = BoardMove::NativeHistory.new(db, engine, package)
      history.prepare
      second = draft.except("imported_until").merge("to" => [], "bcc" => [], "body" => "é" * 250_000)
      target = links.call
      target.prepare(second, Set.new)
      target.delivered(letter.merge("recipients" => [letter["recipients"].first.merge("kept" => false)]), message_id, mapped: mapped)
      issues.clear
      raise "Addressless draft lost" unless target.write(second, accounts, history: history) == writer
      raise "Missing reply warning" unless issues.map(&:last) == [archive::UNLINKED, archive::RETAINED]
      history.finish
      expected = second.except("reply_type", "reply").merge("member" => writer, "id" => 2, "imported_until" => stamp + 180 * 86_400)
      raise "Overlapping archive draft IDs" unless recover.call == [original, expected] && issues.empty?
    end
    raise "Recovery changed protected history" unless sealed == db.query("SELECT entry FROM {prefix}rubyboard_history").rows
    puts "SMF 2.0 unsent archive passed opt-in, expiry, addresses, identity changes, reply links, multipart drafts and rollback."
  end
ensure
  created.reverse_each { |name| db.query("DROP TABLE {prefix}#{name}") }
  connection.close
end
