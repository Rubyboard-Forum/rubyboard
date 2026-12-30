#!/usr/bin/env ruby
# Run against an empty disposable native prefix using the regular private
# move CLI environment. Check the stored value as well as its return package.
require "tmpdir"
require "open3"
require "trilogy"
require "cgi"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_transfer/database"
require_relative "../../lib/board_transfer/command"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"

abort "Set DISPOSABLE_TEST=yes for an empty disposable fixture" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
abort "Unknown native profile" unless BoardMove::ENGINES.include?(engine)


def bridge(engine, action, path, apply: nil)
  command = File.expand_path("../../bin/forum-move", __dir__)
  out, err, status = Open3.capture3({ "OFFLINE_COPY" => "yes", "APPLY" => apply, "RECEIPT" => nil }, command, action, engine, path.to_s)
  raise err unless status.success?
  out
end

def issues(output)
  output.lines.filter_map do |line|
    next unless line.start_with?("{")
    row = JSON.parse(line)
    row if row["kind"] == "signature"
  end
end

Dir.mktmpdir("native-signatures") do |dir|
  input, returned = %w[input returned].map { |name| Pathname.new(dir).join(name).tap { |path| path.mkdir(0o700) } }
  text = "Fishing & old bikes\nCafé, since 1980. John's club"
  signatures = [text, "", "<img src=\"https://example.invalid/a\" onerror=\"alert(1)\">", "[b]bold[/b]", "https://example.invalid/path",
    "www.example.invalid", "example.invalid", "test@example.invalid", "&#91;b&#93;", "Smile :)", "x" * 65_536,
    "control\0text", "Guest signature"]
  package = BoardMove::Package.new(input)
  stamp = Time.now.to_i - 60
  package.write("rubyboard") do |out|
    BoardTransfer.new_file(package.discussions) do |file|
      discussion = BoardTransfer::Writer.new(file, "rubyboard")
      discussion.add("forum", id: 1, name: "Signature transfer")
      discussion.add("topic", id: 1, title: "A discussion", pinned: false, locked: false)
      discussion.add("post", id: 1, author: 1, name: "Signature1", body: "A post", time: stamp)
      discussion.finish
    end
    out.add("section", id: 1, name: "Old club", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    signatures.each_with_index do |signature, index|
      id = index + 1
      out.add("member", id: id, name: "Signature#{id}", time: stamp, signature: signature,
        status: id == signatures.length ? "guest" : "active")
    end
  end
  preview = bridge(engine, "write", input)
  digest = preview[/APPLY=([0-9a-f]{64})/, 1] or raise "No rehearsal digest"
  expected_omissions = (3..signatures.length).to_a
  raise "Preview lacked signature omissions" unless issues(preview).map { |row| row.fetch("id") }.sort == expected_omissions
  applied = bridge(engine, "write", input, apply: digest)
  raise "Signature review changed at commit" unless issues(applied) == issues(preview)

  password = File.read(ENV.fetch("DB_PASSWORD_FILE")).chomp if ENV["DB_PASSWORD_FILE"]
  connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
    password: password, encoding: "utf8mb4")
  prefix = ENV.fetch("PREFIX", BoardTransfer::Command::PREFIXES.fetch(engine.delete("0-9")))
  db = BoardTransfer::Database.new(connection, prefix)
  if engine.start_with?("phpbb")
    stored = db.query("SELECT username,user_sig,user_sig_bbcode_uid,user_sig_bbcode_bitfield FROM {prefix}users WHERE username LIKE 'Signature%'").rows
    raise "Imported signature enabled native BBCode" unless stored.all? { |_, _, uid, bits| uid == "" && bits == "" }
    fields = stored.to_h { |name, signature, *| [name, signature] }
  elsif engine.start_with?("smf")
    fields = db.query("SELECT member_name,signature FROM {prefix}members WHERE member_name LIKE 'Signature%'").rows.to_h
  else
    fields = db.query("SELECT username,signature FROM {prefix}users WHERE username LIKE 'Signature%'").rows.to_h
  end
  expected = engine == "mybb18" ? text : CGI.escapeHTML(text)
  raise "Safe signature did not survive native storage" unless fields.fetch("Signature1") == expected
  (2...signatures.length).each { |id| raise "Unsafe signature reached native storage" unless fields.fetch("Signature#{id}") == "" }
  raise "Anonymous signature reached native storage" unless fields.fetch("Signature#{signatures.length}", "") == ""
  connection.close

  bridge(engine, "read", returned)
  returned_members = {}
  BoardMove::Package.new(returned).each do |row|
    returned_members[row["name"]] = row if row["type"] == "member"
  end
  safe = returned_members.fetch("Signature1")
  raise "Safe signature changed across round trip" unless [safe["signature"], safe["archived_signature"]].compact.reject(&:empty?) == [text]
  (2...signatures.length).each { |id| raise "Unexpected returned signature" unless returned_members.fetch("Signature#{id}")["signature"] == "" }
  puts "#{engine}: safe multiline Unicode signature returned exactly; #{expected_omissions.length} omissions reported"
end
