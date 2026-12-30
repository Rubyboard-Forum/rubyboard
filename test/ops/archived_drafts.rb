#!/usr/bin/env ruby
# SMF 2.0 cannot store these drafts natively. Exercise the protected offline
# return path using actual CLI rehearsals, an independently cloned synthetic
# schema, and fresh temporary directories. Do not use a production prefix.
# DISPOSABLE_TEST=yes PREFIX=rb_drafts_return_ TEMPLATE_PREFIX=qa238s20_ \
#   ruby test/ops/archived_drafts.rb
require "tmpdir"
require "open3"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/native_history_store"

abort "Choose a disposable synthetic schema" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = "smf20"
prefix, template, socket = ENV.values_at("PREFIX", "TEMPLATE_PREFIX", "DB_SOCKET")
abort "Use two distinct prefixes and a local socket" unless [prefix, template].all? { |name| name && /\A[a-zA-Z0-9_]{1,34}\z/.match?(name) } &&
  !prefix.start_with?(template) && !template.start_with?(prefix) && socket&.start_with?("/") && File.socket?(socket)
connection = Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
abort "Use a socket-only synthetic lab" unless connection.query("SELECT @@skip_networking").rows == [[1]]
db = BoardTransfer::Database.new(connection, prefix)
abort "Choose an unused scratch prefix" unless db.table_names.empty?
tables = BoardTransfer::Database.new(connection, template).table_names.reject { |name| name.start_with?("rubyboard_") }
abort "Use a synthetic SMF 2.0 schema without native draft storage" unless (%w[boards topics messages members settings attachments personal_messages pm_recipients] - tables).empty? && !tables.include?("user_drafts")


def check(value, error)
  raise error unless value
end

def invoke(env, *args, error: nil, extra: {})
  program = File.expand_path("../../bin/forum-move", __dir__)
  out, err, status = Open3.capture3(env.merge(extra), program, *args.map(&:to_s))
  if error
    check(!status.success? && error.match?(err), "Expected #{error.inspect}; got #{err}")
  else
    check(status.success?, "Native CLI did not complete #{args.first}: #{err}")
  end
  out
end

created = []
old_key = ENV["HISTORY_KEY_FILE"]
old_root = ENV["MEDIA_ROOT"]
begin
  tables.each do |table|
    db.query("CREATE TABLE {prefix}#{table} LIKE #{template}#{table}")
    created << table
    db.query("ALTER TABLE {prefix}#{table} ENGINE=InnoDB")
    db.query("INSERT INTO {prefix}#{table} SELECT * FROM #{template}#{table}") if table == "settings"
  end
  db = BoardTransfer::Database.new(connection, prefix)
  db.query("UPDATE {prefix}settings SET value='photos' WHERE variable='attachmentUploadDir'")
  db.query("UPDATE {prefix}settings SET value='faces' WHERE variable IN ('custom_avatar_dir','avatar_directory')")
  db.query("UPDATE {prefix}settings SET value='0' WHERE variable IN ('recycle_board','recycle_enable')")
  db.query("ALTER TABLE {prefix}membergroups AUTO_INCREMENT=10") if tables.include?("membergroups")

  Dir.mktmpdir("rb-draft-archive-") do |tmp|
    root = Pathname.new(tmp).realpath
    new_dir = ->(name) { root.join(name).tap { |dir| dir.mkdir(0o700) } }
    media = new_dir.call("media")
    %w[photos faces].each { |name| media.join(name).mkdir(0o700) }
    key = root.join("history.key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"], ENV["MEDIA_ROOT"] = key.to_s, media.to_s
    env = { "PREFIX" => prefix, "MEDIA_ROOT" => media.to_s, "HISTORY_KEY_FILE" => key.to_s,
      "PRESERVE_DRAFTS" => "yes", "OFFLINE_COPY" => "yes", "APPLY" => nil, "RECEIPT" => nil }
    stamp = Time.now.to_i - 300
    forum_base = { "member" => 1, "forum" => 11, "topic" => 0, "time" => stamp,
      "subject" => "Private survey draft", "body" => "Editable café [b]private[/b] & <draft>\n\"literal\"", "markup" => "bbcode",
      "question" => "Private choice?", "options" => "First choice\nSecond choice", "days" => "7", "expires_at" => stamp + 7200 }
    drafts = [
      forum_base.merge("id" => 501),
      forum_base.merge("id" => 502, "body" => "Competing draft in the same forum"),
      forum_base.merge("id" => 503, "topic" => 21, "subject" => "Private reply draft", "body" => "Reply rather than publish", "markup" => "markdown"),
      forum_base.merge("id" => 504, "member" => 2, "forum" => 12, "subject" => "Owner two private draft", "body" => "Other owner's original", "markup" => "plain")
    ]
    # Exact duplicate versions remain independent records, including time.
    drafts << drafts[1].merge("id" => 505)
    expired = forum_base.merge("id" => 506, "subject" => "Expired forum original", "expires_at" => stamp + 10)
    future = forum_base.merge("id" => 507, "subject" => "Future forum original", "time" => stamp + 1200)
    mail = [
      { "id" => 601, "member" => 1, "time" => stamp, "subject" => "Confidential unsent letter", "body" => "Private draft letter café & <text>\nNever delivered",
        "to" => [2], "bcc" => [3], "imported_until" => stamp + 3600 },
      { "id" => 602, "member" => 2, "time" => stamp, "subject" => "Unaddressed private draft", "body" => "No recipients yet",
        "to" => [], "bcc" => [], "imported_until" => stamp + 4800 }
    ]
    expired_mail = mail.first.merge("id" => 603, "subject" => "Expired private letter", "imported_until" => stamp + 10)
    future_mail = mail.first.merge("id" => 604, "subject" => "Future private letter", "time" => stamp + 1200)
    multipart = ("Private binary draft attachment\x00\xff\x01".b * 24_000) + SecureRandom.random_bytes(31)
    files = [
      [{ "id" => 701, "draft" => 501, "time" => stamp, "name" => "Private multipart proof.bin", "released" => true }, multipart],
      [{ "id" => 702, "draft" => 501, "time" => stamp + 1, "name" => "Held notes.txt", "released" => false }, "Synthetic held attachment".b],
      [{ "id" => 703, "draft" => 503, "time" => stamp, "name" => "Reply draft attachment.bin", "released" => false }, "Private reply bytes\x00\xff".b],
      [{ "id" => 704, "draft" => 504, "time" => stamp, "name" => "Other owner file.bin", "released" => true }, "Independent file\x00\xff".b]
    ]
    expired_file = [{ "id" => 705, "draft" => 506, "time" => stamp, "name" => "Expired parent file.bin", "released" => false }, "Expired original".b]
    source = new_dir.call("source")
    BoardMove::Package.new(source).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "rubyboard")
        [[11, 21, 31, 1, "Public first"], [12, 22, 32, 2, "Public second"]].each do |forum, topic, post, member, text|
          writer.add("forum", id: forum, name: "Forum #{forum}")
          writer.add("topic", id: topic, title: "Topic #{topic}", pinned: false, locked: false)
          writer.add("post", id: post, author: member, name: %w[none Alpha Beta][member], time: stamp, body: text)
        end
        writer.finish
      end
      out.add("section", id: 1, name: "Draft archive fixtures", position: 1)
      [11, 12].each { |id| out.add("branch", id: id, section: 1, parent: 0, position: id, description: "", access: "staff") }
      %w[Alpha Beta Gamma].each_with_index do |name, index|
        out.add("member", id: index + 1, name: name, signature: "", status: "active", time: stamp - 1000)
      end
      (drafts + [expired, future]).each { |row| out.add("draft", **row) }
      (mail + [expired_mail, future_mail]).each { |row| out.add("mail_draft", **row) }
      (files + [expired_file]).each { |row, bytes| out.image("draft_file", bytes, **row) }
    end
    # No key, no protected draft capture. The failed write leaves even the
    # ordinary destination tables unchanged.
    stock_counts = -> { tables.to_h { |table| [table, db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0, 0)] } }
    before = stock_counts.call
    invoke(env, "write", engine, source, error: /HISTORY_KEY_FILE/i, extra: { "HISTORY_KEY_FILE" => nil })
    check(stock_counts.call == before && Dir.glob(media.join("**/*").to_s).none? { |path| File.file?(path) }, "Key rejection changed the native target")
    invoke(env, "write", engine, source, error: /prepare|history/i)
    check(stock_counts.call == before && !BoardTransfer::Database.new(connection, prefix).table_names.include?("rubyboard_history"),
      "Unprepared protected draft capture created native rows or history storage")
    invoke(env, "prepare-history", engine, key)
    created << "rubyboard_history"
    initial_archive = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows
    trial = invoke(env, "write", engine, source)
    approval = trial[/APPLY=([a-f0-9]{64})/, 1]
    check(approval, "Missing protected draft rehearsal approval")
    check(stock_counts.call == before && db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows == initial_archive, "Rehearsal left native rows or encrypted records")
    invoke(env, "write", engine, source, error: /review|rehears|changed|approval/i, extra: { "PRESERVE_DRAFTS" => "no", "APPLY" => approval })
    check(stock_counts.call == before && db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows == initial_archive, "Changed preservation decision was applied")
    receipt = root.join("receipt.jsonl")
    applied = invoke(env, "write", engine, source, extra: { "APPLY" => approval, "RECEIPT" => receipt.to_s })
    check(applied.include?("Committed."), "Protected draft write did not commit")
    mappings = receipt.readlines.map { |line| JSON.parse(line) }.group_by { |row| row["kind"] }
    maps = %w[member forum topic].to_h do |kind|
      rows = mappings.fetch(kind).to_h { |row| [row.fetch("source"), row.fetch("destination")] }
      [kind, rows]
    end
    check(maps["member"].keys.sort == [1, 2, 3] && maps["forum"].keys.sort == [11, 12] && maps["topic"].keys.sort == [21, 22], "Incomplete parent mappings")
    check(db.query("SELECT body FROM {prefix}messages ORDER BY id_msg").rows.flatten == ["Public first", "Public second"], "Draft text entered native posts or public text changed")
    check(db.query("SELECT COUNT(*) FROM {prefix}topics").rows == [[2]], "Draft generated a live topic")
    %w[attachments personal_messages pm_recipients polls poll_choices log_notify].each do |table|
      check(db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows == [[0]], "Private draft changed native #{table}")
    end
    check(db.query("SELECT instant_messages,unread_messages FROM {prefix}members").rows.all? { |row| row == [0, 0] }, "Draft reached inbox counters")
    check(!BoardTransfer::Database.new(connection, prefix).table_names.include?("user_drafts") && Dir.glob(media.join("**/*").to_s).none? { |path| File.file?(path) }, "Archive created native draft storage or live files")
    named_secrets = (drafts + [expired, future]).map { |row| row["body"] } + (mail + [expired_mail, future_mail]).map { |row| row["subject"] } + files.map { |row, _| row["name"] }
    raw_history = db.query("SELECT entry FROM {prefix}rubyboard_history ORDER BY seq").rows.flatten
    check(raw_history.none? { |token| named_secrets.any? { |text| token.include?(text) } || token.include?(Base64.strict_encode64(multipart.byteslice(0, 60))) }, "Private draft text, label or bytes stored in readable history")
    archive_rows = []
    db.snapshot do
      BoardMove::NativeHistoryStore.new(db, engine, BoardMove::HistoryCipher.load!(key)).read { |row| archive_rows << row }
    end
    %w[draft_original mail_draft draft_upload].zip([drafts.size, mail.size, files.size]).each do |kind, count|
      check(archive_rows.count { |row| row["kind"] == "#{kind}_head" } == count && archive_rows.any? { |row| row["kind"] == "#{kind}_part" }, "Wrong encrypted #{kind} record count or lost parts")
    end
    check(archive_rows.count { |row| row["kind"] == "draft_upload_part" } > files.size, "No multipart attachment archived")
    after_apply = stock_counts.call
    after_archive = db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows

    read_package = lambda do |name, enabled: true|
      returned = new_dir.call(name)
      invoke(env, "read", engine, returned, extra: { "PRESERVE_DRAFTS" => enabled ? "yes" : "no" })
      package = BoardMove::Package.new(returned)
      rows = []
      package.each { |row| rows << row }
      [package, rows]
    end
    mapped_draft = lambda do |row|
      row.except("id").merge("type" => "draft", "member" => maps["member"].fetch(row["member"]), "forum" => maps["forum"].fetch(row["forum"]),
        "topic" => row["topic"].zero? ? 0 : maps["topic"].fetch(row["topic"]))
    end
    mapped_mail = lambda do |row|
      row.except("id").merge("type" => "mail_draft", "member" => maps["member"].fetch(row["member"]),
        "to" => row["to"].map { |id| maps["member"].fetch(id) }, "bcc" => row["bcc"].map { |id| maps["member"].fetch(id) })
    end
    compare = lambda do |package, rows, expected_drafts, expected_mail, expected_files|
      actual_drafts = rows.select { |row| row["type"] == "draft" }
      actual_mail = rows.select { |row| row["type"] == "mail_draft" }
      actual_files = rows.select { |row| row["type"] == "draft_file" }
      check(actual_drafts.map { |row| row.except("id") }.tally == expected_drafts.map(&mapped_draft).tally, "Forum draft content, owner, destination, duplicates or expiry changed")
      check(actual_mail.map { |row| row.except("id") }.tally == expected_mail.map(&mapped_mail).tally, "Mail draft text, BCC/TO recipients, owner or expiry changed")
      [actual_drafts, actual_mail, actual_files].each do |records|
        check(records.map { |row| row["id"] }.uniq.size == records.size, "Duplicate returned draft identifier")
      end
      check(actual_files.size == expected_files.size, "Draft file count changed")
      expected_files.each do |file, bytes|
        got = actual_files.find { |row| row["name"] == file["name"] }
        parent = expected_drafts.find { |row| row["id"] == file["draft"] }
        result_parent = actual_drafts.find { |row| row["id"] == got&.fetch("draft") }
        check(got && got["released"] == false && got["time"] == file["time"] && result_parent &&
          result_parent.except("id") == mapped_draft.call(parent) && package.bytes(got) == bytes,
          "Draft file lost bytes, private hold, timestamp or matching parent")
      end
      check(rows.none? { |row| %w[message mail_item mail_file attachment image].include?(row["type"]) ||
        (row["type"] == "history" && row.fetch("record").fetch("kind").match?(/\A(draft_original|mail_draft|draft_upload)_(head|part)\z/)) },
        "Draft entered live/public records or unwrapped native history")
      check(rows.select { |row| row["type"] == "issue" }.none? { |row| named_secrets.any? { |text| row.fetch("reason").include?(text) } }, "Draft issue exposed private content")
    end
    package, rows = read_package.call("returned")
    compare.call(package, rows, drafts, mail, files)
    _, off = read_package.call("disabled", enabled: false)
    check(off.none? { |row| %w[draft draft_file mail_draft].include?(row["type"]) ||
      (row["type"] == "history" && row.fetch("record").fetch("kind").match?(/\A(draft_original|mail_draft|draft_upload)_(head|part)\z/)) }, "Opt-out returned private draft content")
    off_raw = root.join("disabled/records.jsonl").binread
    check(named_secrets.none? { |value| off_raw.include?(value.b) }, "Opt-out plaintext contains draft content")
    no_key = new_dir.call("no-key")
    invoke(env, "read", engine, no_key, error: /HISTORY_KEY_FILE/i, extra: { "HISTORY_KEY_FILE" => nil })
    check(no_key.children.empty?, "No-key read left a partial package")

    # Each changed native identity is committed only on this private scratch
    # schema while the CLI reads it. Restore the original native row before
    # the next scenario, then verify the exact archive is still untouched.
    owner_one = maps["member"].fetch(1)
    recipient = maps["member"].fetch(3)
    member_change = lambda do |id, name, &assertion|
      registered = db.query("SELECT date_registered FROM {prefix}members WHERE id_member=#{id}").rows.dig(0, 0)
      db.update("members", "id_member", id, date_registered: registered + 60)
      begin
        assertion.call(*read_package.call(name))
      ensure
        db.update("members", "id_member", id, date_registered: registered)
      end
    end
    member_change.call(owner_one, "owner-changed") do |out, changed|
      compare.call(out, changed, drafts.select { |row| row["member"] == 2 }, mail.select { |row| row["member"] == 2 }, files.select { |row, _| row["draft"] == 504 })
      check(changed.any? { |row| row["type"] == "issue" }, "Missing changed-owner review issue")
    end
    member_change.call(recipient, "recipient-changed") do |out, changed|
      compare.call(out, changed, drafts, mail.reject { |row| row["bcc"].include?(3) }, files)
      check(changed.any? { |row| row["type"] == "issue" }, "Missing changed-recipient review issue")
    end
    board = maps["forum"].fetch(11)
    board_name = db.query("SELECT name FROM {prefix}boards WHERE id_board=#{board}").rows.dig(0, 0)
    db.update("boards", "id_board", board, name: "Reallocated destination forum")
    begin
      out, changed = read_package.call("forum-changed")
      compare.call(out, changed, drafts.select { |row| row["forum"] == 12 }, mail, files.select { |row, _| row["draft"] == 504 })
      check(changed.any? { |row| row["type"] == "issue" }, "Missing changed-forum review issue")
    ensure
      db.update("boards", "id_board", board, name: board_name)
    end
    topic = maps["topic"].fetch(21)
    approval_state = db.query("SELECT approved FROM {prefix}topics WHERE id_topic=#{topic}").rows.dig(0, 0)
    db.update("topics", "id_topic", topic, approved: 0)
    begin
      out, changed = read_package.call("topic-missing")
      compare.call(out, changed, drafts.reject { |row| row["topic"] == 21 }, mail, files.reject { |row, _| row["draft"] == 503 })
      check(changed.any? { |row| row["type"] == "issue" }, "Missing unavailable-topic review issue")
    ensure
      db.update("topics", "id_topic", topic, approved: approval_state)
    end
    package, restored = read_package.call("restored")
    compare.call(package, restored, drafts, mail, files)
    check(stock_counts.call == after_apply && db.query("SELECT seq,entry FROM {prefix}rubyboard_history ORDER BY seq").rows == after_archive,
      "Protected read changed native counts or encrypted archive")
  end
  puts "SMF 2.0 protected draft CLI: duplicate new/reply drafts, poll and markup, unsent TO/BCC mail, exact deadlines, multipart held draft files, digest rollback/apply, no native delivery or files, opt-out/no-key, changed owners/forums/recipients and missing topic all verified"
ensure
  ENV["HISTORY_KEY_FILE"], ENV["MEDIA_ROOT"] = old_key, old_root
  created.reverse_each { |table| db.query("DROP TABLE {prefix}#{table}") }
  connection.close
end
