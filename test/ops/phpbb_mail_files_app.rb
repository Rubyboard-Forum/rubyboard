#!/usr/bin/env ruby
# Use a fresh installed phpBB 3.3 fixture and private scratch directory.
# The native PHP app checks are performed separately over loopback HTTP.
require "json"
require "open3"
require "pathname"
require "digest"
require "securerandom"
require "trilogy"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"

abort "Set DISPOSABLE_TEST=yes for a newly installed local clone" unless ENV["DISPOSABLE_TEST"] == "yes"
abort "Use a dedicated nonempty table prefix" unless /\A[a-zA-Z0-9_]{1,40}\z/.match?(ENV.fetch("PREFIX"))
phase, location = ARGV
root = Pathname.new(location.to_s)
abort "Use a private, absolute scratch directory outside the web root" unless root.absolute? && root.realpath == root && root.directory? && (root.stat.mode & 0o077).zero?
ENV["OFFLINE_COPY"] = "yes"
ENV["MEDIA_ROOT"] = root.join("phpBB3").realpath.to_s
command = File.expand_path("../../bin/forum-move", __dir__)

NAMES = %w[Alice Bob Clare Dave Eve Frank].freeze
MAILS = {
  1 => "Group BCC and protected files",
  2 => "Recipient only with omitted file",
  3 => "Sent only with protected file",
  4 => "Literal inline markers"
}.freeze
ZIP = "PK\x05\x06".b + "\0".b * 18
FILES = {
  501 => [1, "Field notes.txt", "Private synthetic field notes.\n".b, true],
  502 => [1, "Agenda.zip", ZIP, true],
  503 => [1, "Held notes.txt", "Held synthetic file".b, false],
  504 => [1, "Active page.html", "<html><script>void(0)</script></html>".b, true],
  505 => [2, "Recipient only.txt", "No sender mailbox file".b, true],
  506 => [1, "Disguised.zip", "\x7fELF synthetic executable".b, true],
  507 => [1, "Photo.jpg", "\xff\xd8synthetic unsupported picture\xff\xd9".b, true],
  508 => [3, "Sent only.txt", "Only the retained sender".b, true],
  509 => [4, "Visible text only.txt", "Literal markers do not control the attachment".b, true]
}.freeze
SAFE_IDS = [501, 502, 508, 509].freeze


def check(value, message)
  raise message unless value
end

def move(command, action, path, apply: nil, receipt: nil)
  output, error, status = Open3.capture3({ "APPLY" => apply, "RECEIPT" => receipt&.to_s }, command, action, "phpbb33", path.to_s)
  check(status.success?, "Native move failed: #{error}")
  output
end

def recipient(member, blind: false, kept: true, via_group: false, read: false)
  row = { "member" => member, "blind" => blind, "kept" => kept, "read" => read }
  row["via_group"] = true if via_group
  row
end

def write_fixture(root)
  input = root.join("package")
  return input if input.directory? && input.join("records.jsonl").file?
  input.mkdir(0o700)
  stamp = Time.now.to_i - 60
  package = BoardMove::Package.new(input)
  package.write("rubyboard") do |out|
    BoardTransfer.new_file(package.discussions) do |file|
      text = BoardTransfer::Writer.new(file, "rubyboard")
      text.add("forum", id: 1, name: "Attachment fixture forum")
      text.add("topic", id: 1, title: "Attachment fixture topic", pinned: false, locked: false)
      text.add("post", id: 1, author: 1, name: "Alice", time: stamp, body: "Public fixture body")
      text.finish
    end
    out.add("section", id: 1, name: "Synthetic attachment fixture", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    NAMES.each_with_index do |member, index|
      out.add("member", id: index + 1, name: member, signature: "", status: "active", time: stamp)
    end
    [[10, "Planning group"], [11, "Blind committee"]].each do |id, name|
      out.add("access_group", id: id, table: "groups", name: name, data: { "id" => id, "name" => name })
    end
    [[4, 10], [3, 11], [4, 11]].each do |member, group|
      out.add("access_member", table: "memberships", member: member, group: group, active: true,
        data: { "member_id" => member, "group_id" => group })
    end
    base = { "sender" => 1, "sent" => true, "time" => stamp }
    rows = [
      base.merge("id" => 1, "subject" => MAILS[1], "body" => "Group and BCC fixture body",
        "recipients" => [recipient(2), recipient(5, blind: true), recipient(3, blind: true, via_group: true), recipient(6, blind: true, kept: false)],
        "groups" => [{ "id" => 10, "blind" => false }, { "id" => 11, "blind" => true }]),
      base.merge("id" => 2, "subject" => MAILS[2], "body" => "Recipient only body", "sent" => false,
        "recipients" => [recipient(2)]),
      base.merge("id" => 3, "subject" => MAILS[3], "body" => "Sent only body", "recipients" => [recipient(2, kept: false)]),
      base.merge("id" => 4, "subject" => MAILS[4], "body" => "[attachment=0]Filename.txt[/attachment]\n<!-- ia0 --> <script>literal body</script>",
        "recipients" => [recipient(2)])
    ]
    rows.each { |row| out.add("mail_item", **row) }
    FILES.each do |id, (mail, name, bytes, released)|
      out.image("mail_file", bytes, id: id, mail: mail, name: name, released: released)
    end
  end
  input
end

def control_message(db, sender, subject, to, bcc, copies, attachment: 1)
  id = db.insert("privmsgs", author_id: sender, message_time: Time.now.to_i - 60, message_subject: subject,
    message_text: "<t>Synthetic source control</t>", to_address: to, bcc_address: bcc, message_attachment: attachment)
  copies.each do |member, folder, deleted|
    db.insert("privmsgs_to", msg_id: id, author_id: sender, user_id: member, folder_id: folder, pm_deleted: deleted, pm_new: 0, pm_unread: 0)
  end
  id
end

def control_file(db, upload, name, poster, message, bytes: "Synthetic source control bytes".b, physical: nil,
    orphan: 0, topic: 0, in_message: 1, incorrect_size: false)
  unless physical
    physical = "#{poster}_#{SecureRandom.hex(16)}"
    File.open(upload.join(physical), File::WRONLY | File::CREAT | File::EXCL, 0o640) do |file|
      file.binmode
      file.write(bytes)
    end
  end
  id = db.insert("attachments", post_msg_id: message, in_message: in_message, topic_id: topic, is_orphan: orphan,
    poster_id: poster, physical_filename: physical, real_filename: name, attach_comment: "", extension: "txt",
    mimetype: "application/octet-stream", filesize: bytes.bytesize + (incorrect_size ? 1 : 0), filetime: Time.now.to_i)
  [id, physical]
end

connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
  password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]), encoding: "utf8mb4")
db = BoardTransfer::Database.new(connection, ENV.fetch("PREFIX"))
check(db.query("SELECT config_value FROM {prefix}config WHERE config_name='sitename'").rows == [["Synthetic native PM file rehearsal"]], "Expected dedicated synthetic board")
upload = root.join("phpBB3", "files")
check(db.query("SELECT config_value FROM {prefix}config WHERE config_name='upload_path'").rows == [["files"]], "Expected native fixture upload directory")

begin
  if phase == "prepare"
    write_fixture(root)
    puts "Prepared synthetic private package with #{FILES.size} protected files and four envelopes"
  elsif phase == "import"
    check(db.query("SELECT COUNT(*) FROM {prefix}privmsgs").rows == [[0]], "Expected fresh native PM tables")
    check(db.query("SELECT COUNT(*) FROM {prefix}attachments").rows == [[0]], "Expected fresh native attachment table")
    input = write_fixture(root)
    before = upload.children.map(&:basename).sort
    review = move(command, "write", input)
    digest = review[/APPLY=([0-9a-f]{64})/, 1] or raise "Missing reviewed approval"
    check(before == upload.children.map(&:basename).sort, "Native trial left attachment files behind")
    check(db.query("SELECT COUNT(*) FROM {prefix}attachments").rows == [[0]], "Native trial left attachment rows behind")
    receipt = root.join("receipt.jsonl")
    result = move(command, "write", input, apply: digest, receipt: receipt)
    BoardTransfer.new_file(root.join("move-review.log")) { |file| file.write(review + result) }
    ids = receipt.readlines.map { |line| JSON.parse(line) }.filter_map do |row|
      [NAMES.fetch(row["source"] - 1), row["destination"]] if row["kind"] == "member"
    end.to_h
    check(ids.keys.sort == NAMES.sort, "Missing member receipt")
    a, b, c, _d, e, _f = ids.values_at(*NAMES)
    messages = db.query("SELECT msg_id,message_subject,message_attachment,to_address,bcc_address FROM {prefix}privmsgs ORDER BY msg_id").rows.to_h do |id, subject, flag, to, bcc|
      [subject, { id: id, flag: flag, to: to, bcc: bcc }]
    end
    check(messages.keys.sort == MAILS.values.sort, "Native mail envelopes changed")
    expected = { 1 => [a, b, c, e], 2 => [b], 3 => [a], 4 => [a, b] }
    messages.each do |subject, row|
      native = db.query("SELECT user_id,folder_id,pm_deleted,pm_new FROM {prefix}privmsgs_to WHERE msg_id=#{row[:id]} ORDER BY user_id,folder_id").rows
      wanted = expected.fetch(MAILS.key(subject))
      check(native.map(&:first).sort == wanted.sort && native.all? { |values| values[2..3] == [0, 0] && [-1, 0].include?(values[1]) }, "Native mail has an unauthorized or deleted/held mailbox row")
      row[:copies] = native.to_h { |member, folder, *| [member, folder] }
    end
    group = messages.fetch(MAILS[1])
    check(group[:to].split(":").grep(/\Au_/) == ["u_#{b}"] && group[:bcc].split(":").grep(/\Au_/).sort == ["u_#{e}", "u_#{ids.fetch('Frank')}"].sort &&
      group[:to].split(":").grep(/\Ag_/).one? && group[:bcc].split(":").grep(/\Ag_/).one?, "Concealed group deliveries expanded into native headers")
    attached = []
    rows = db.query("SELECT attach_id,post_msg_id,topic_id,in_message,poster_id,is_orphan,physical_filename,real_filename,extension,mimetype,filesize FROM {prefix}attachments ORDER BY attach_id").rows
    check(rows.size == SAFE_IDS.size, "Expected exact released safe attachment set, got #{rows.size}")
    rows.each do |id, native_msg, topic, in_message, poster, orphan, physical, name, ext, mime, size|
      source_id = SAFE_IDS.find { |file_id| FILES.fetch(file_id)[1] == name } or raise "Unexpected native attachment filename"
      mail, _, bytes, _ = FILES.fetch(source_id)
      check(native_msg == messages.fetch(MAILS[mail])[:id] && topic == 0 && in_message == 1 && poster == a && orphan == 0 && mime == "application/octet-stream", "Native attachment is not a protected inert PM attachment")
      check(ext == File.extname(name).delete_prefix('.') && size == bytes.bytesize && upload.join(physical).file? && upload.join(physical).binread == bytes, "Native attachment bytes or type changed")
      attached << { id: id, source: source_id, mail: MAILS[mail], native_message: native_msg, name: name, physical: physical, bytes_sha256: Digest::SHA256.hexdigest(bytes), owners: expected.fetch(mail).map { |uid| ids.key(uid) } }
    end
    messages.each do |subject, row|
      check(row[:flag] == (attached.any? { |item| item[:mail] == subject } ? 1 : 0), "Native message attachment flag inaccurate")
    end
    BoardTransfer.new_file(root.join("fixture.json")) { |file| file.puts JSON.generate(users: ids, messages: messages, files: attached) }
    puts "Native private move: four envelopes, four safe PM files, exact authorized copies, unsafe/held/one-sided files omitted; trial left no native files"
  elsif phase == "verify"
    manifest = JSON.parse(root.join("fixture.json").read)
    output = root.join("returned")
    output.mkdir(0o700)
    move(command, "read", output)
    returned = BoardMove::Package.new(output)
    records = []
    returned.each { |row| records << row }
    mail = records.select { |row| %w[message mail_item].include?(row["type"]) }.to_h { |row| [row["subject"], row] }
    group = mail.fetch(MAILS[1])
    ids = manifest.fetch("users")
    check(group["sent"] && group.fetch("recipients").none? { |copy| copy["member"] == ids["Clare"] && copy["kept"] }, "Deleted group recipient resurrected")
    check(group.fetch("recipients").any? { |copy| copy["member"] == ids["Bob"] && copy["kept"] }, "Independent retained recipient lost")
    files = records.select { |row| row["type"] == "mail_file" }
    expected = manifest.fetch("files").reject { |item| item["mail"] == MAILS[3] } # the last sender-only copy is deleted through native UI
    check(files.map { |row| row["id"] }.sort == expected.map { |item| item["id"] }.sort, "Unexpected private file appeared on return")
    expected.each do |item|
      file = files.find { |row| row["id"] == item["id"] }
      check(file && file["mail"] == item["native_message"] && Digest::SHA256.hexdigest(returned.bytes(file)) == item["bytes_sha256"], "Native return lost private attachment or ownership")
      check(file["released"] != true, "Returned private file bypassed source review")
    end
    check(files.none? { |row| row["id"] == manifest.fetch("files").find { |item| item["mail"] == MAILS[3] }["id"] }, "Deleted last-copy file resurrected")
    puts "Offline return preserved group recipient deletion and the three remaining reviewed private files with exact bytes; last-copy file remained absent"
  elsif phase == "source-controls"
    check(root.join("returned", "records.jsonl").file? && !root.join("controls-return").exist?, "Run the safe native application and return checks first")
    manifest = JSON.parse(root.join("fixture.json").read)
    alice, bob, _clare, dave, _eve, frank = manifest.fetch("users").values_at(*NAMES)
    kept_bytes = "Recipient-only retained native source bytes.\n".b
    rejected = []
    valid_id = valid_mail = nil
    db.snapshot(write: true, commit: true) do
      valid_mail = control_message(db, alice, "Source recipient-only file", "u_#{bob}:u_#{dave}", "u_#{frank}",
        [[bob, 0, 0], [dave, -3, 0], [frank, 0, 1]])
      valid_id, valid_path = control_file(db, upload, "Control retained.txt", alice, valid_mail, bytes: kept_bytes)
      dead = control_message(db, alice, "Source abandoned file", "u_#{dave}", "u_#{frank}", [[dave, -3, 0], [frank, 0, 1]])
      rejected << control_file(db, upload, "Control abandoned.txt", alice, dead).first
      rejected << control_file(db, upload, "Control orphan.txt", alice, 0, orphan: 1).first
      rejected << control_file(db, upload, "Control missing parent.txt", alice, 999999).first
      rejected << control_file(db, upload, "Control wrong sender.txt", dave, valid_mail).first
      rejected << control_file(db, upload, "Control wrong topic.txt", alice, valid_mail, topic: 123).first
      rejected << control_file(db, upload, "Control wrong size.txt", alice, valid_mail, incorrect_size: true).first
      duplicate_id, duplicate_path = control_file(db, upload, "Control duplicate A.txt", alice, valid_mail)
      rejected << duplicate_id
      rejected << control_file(db, upload, "Control duplicate B.txt", alice, valid_mail, physical: duplicate_path).first
      unlinked = control_message(db, alice, "Source unlinked file", "u_#{bob}", "", [[bob, 0, 0]], attachment: 0)
      rejected << control_file(db, upload, "Control unlinked.txt", alice, unlinked).first
      post = db.query("SELECT post_id,topic_id FROM {prefix}posts WHERE poster_id=#{alice}").rows.first
      check(post, "Missing synthetic imported post for shared-path control")
      rejected << control_file(db, upload, "Control reused private path.txt", alice, post[0], in_message: 0, topic: post[1],
        bytes: kept_bytes, physical: valid_path).first
    end
    output = root.join("controls-return")
    output.mkdir(0o700)
    move(command, "read", output)
    extracted = BoardMove::Package.new(output)
    records = []
    extracted.each { |row| records << row }
    files = records.select { |row| %w[mail_file attachment image].include?(row["type"]) }
    check(files.none? { |row| rejected.include?(row["id"]) }, "Orphaned or mismatched private file escaped into a package")
    control = files.find { |row| row["id"] == valid_id }
    check(control && control["type"] == "mail_file" && control["mail"] == valid_mail && control["released"] == false &&
      extracted.bytes(control) == kept_bytes, "Verified recipient-only source file was not preserved in quarantine")
    letter = records.find { |row| row["type"] == "mail_item" && row["id"] == valid_mail }
    check(letter && !letter["sent"] && letter.fetch("recipients").map { |copy| [copy["member"], copy["kept"]] }.to_h ==
      { bob => true, dave => false, frank => false }, "Held/deleted native source rows became retained readers")
    issue_ids = records.select { |row| row["type"] == "issue" }.map { |row| row["id"] }
    check(rejected.all? { |id| issue_ids.include?(id) }, "Source file omissions were not reported")
    puts "Native source controls: recipient-only file stayed quarantined to retained Bob; ten orphan/dead/unlinked/mismatched/shared-path file rows omitted and reported"
  else
    abort "Usage: phpbb_mail_files_app.rb prepare|import|verify|source-controls /private/scratch"
  end
ensure
  connection.close
end
