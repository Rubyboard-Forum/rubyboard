# Run only against fresh synthetic installation schemas. Leave the committed
# native data available so the caller can check access using the actual app.
require "tmpdir"
require "open3"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"

module MailFixture
  module_function

  def recipient(member, blind: false, kept: true, read: false)
    { "member" => member, "blind" => blind, "kept" => kept, "read" => read }
  end

  def examples(time)
    rows = [
      [true, [recipient(2), recipient(3, read: true), recipient(4, blind: true)]],
      [false, [recipient(2)]],
      [true, [recipient(3, kept: false)]],
      [true, [recipient(2, read: true), recipient(4, blind: true, kept: false)]]
    ]
    rows.each_with_index.map do |(sent, copies), index|
      id = index + 1
      { "id" => id, "sender" => 1, "sent" => sent, "recipients" => copies,
        "subject" => "Club #{id}", "body" => "Private café & film #{id}", "time" => time + id }
    end
  end

  def invoke(engine, action, path, apply: nil, receipt: nil)
    command = File.expand_path("../../bin/forum-move", __dir__)
    env = { "OFFLINE_COPY" => "yes", "APPLY" => apply, "RECEIPT" => receipt&.to_s }
    out, err, status = Open3.capture3(env, command, action, engine, path.to_s)
    raise err unless status.success?
    out
  end

  def write_input(dir, time)
    package = BoardMove::Package.new(dir)
    package.write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        text = BoardTransfer::Writer.new(file, "rubyboard")
        text.add("forum", id: 1, name: "Club")
        text.add("topic", id: 1, title: "Test", pinned: false, locked: false)
        text.add("post", id: 1, author: 1, name: "Alice", time: time, body: "Test")
        text.finish
      end
      out.add("section", id: 1, name: "Photos", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      %w[Alice Bob Clare Dave].each_with_index do |member, i|
        out.add("member", id: i + 1, name: member, signature: "", status: "active", time: time)
      end
      examples(time).each { |row| out.add("mail_item", **row) }
    end
  end

  def compare(returned, ids, time)
    records = []
    BoardMove::Package.new(returned).each do |row|
      records << row if %w[message mail_item].include?(row["type"]) && row["subject"].to_s.match?(/\AClub [1-4]\z/)
    end
    raise "Expected exactly four retained messages, got #{records.size}" unless records.size == 4
    examples(time).each do |expected|
      row = records.find { |item| item["subject"] == expected["subject"] }
      raise "Missing #{expected['subject']}" unless row && row["type"] == "mail_item"
      raise "Sender mismatch" unless row["sender"] == ids.fetch(1)
      %w[body time sent].each { |key| raise "#{key} mismatch on #{expected['id']}" unless row[key] == expected[key] }
      copies = row.fetch("recipients").sort_by { |copy| ids.key(copy.fetch("member")) }
      raise "Recipient count changed on #{expected['id']}" unless copies.size == expected["recipients"].size
      expected["recipients"].zip(copies).each do |wanted, got|
        raise "Address mismatch" unless got["member"] == ids.fetch(wanted["member"])
        %w[blind kept read].each do |field|
          next if field == "read" && !wanted["kept"]
          raise "#{field} changed on #{expected['id']}" unless wanted[field] == got[field]
        end
      end
    end
  end

  def run(engine)
    require "trilogy"
    require_relative "../../lib/board_transfer/database"
    abort "Use an empty disposable installation" unless ENV["DISPOSABLE_TEST"] == "yes" && BoardMove::ENGINES.include?(engine)
    Dir.mktmpdir("mail-bridge") do |dir|
      root = Pathname.new(dir).realpath
      source, returned = %w[input output].map { |name| root.join(name).tap { |path| path.mkdir(0o700) } }
      time = Time.now.to_i - 100
      write_input(source, time)
      trial = invoke(engine, "write", source)
      digest = trial[/APPLY=([0-9a-f]{64})/, 1] or raise "No trial approval"
      receipt = root.join("receipt.jsonl")
      result = invoke(engine, "write", source, apply: digest, receipt: receipt)
      records = receipt.readlines.map { |line| JSON.parse(line) }
      summary = records.last
      unless summary["complete"] && summary.fetch("warnings_by_kind").values.sum == summary["review"]
        raise "Incomplete native warning summary"
      end
      ids = records.filter_map do |row|
        [row["source"], row["destination"]] if row["kind"] == "member"
      end.to_h
      raise "Incomplete member receipt" unless ids.size == 4
      connection = Trilogy.new(socket: ENV.fetch("DB_SOCKET"), database: ENV.fetch("DB_NAME"),
        username: ENV.fetch("DB_USER"), password: (File.read(ENV["DB_PASSWORD_FILE"]).chomp if ENV["DB_PASSWORD_FILE"]),
        encoding: "utf8mb4")
      begin
        yield BoardTransfer::Database.new(connection, ENV.fetch("PREFIX")), ids, result
      ensure
        connection.close
      end
      invoke(engine, "read", returned)
      compare(returned, ids, time)
      puts "#{engine}: blind recipients, one-sided retention, mixed read state and deletion passed"
    end
  end
end
