# Run with bin/rails runner in an isolated, empty test database. Exercise the
# largest supported delivery list through the same importer as a private move.
require "tmpdir"
abort "Use a fresh disposable test database." unless Rails.env.test? && ENV["DISPOSABLE_TEST"] == "yes" &&
  Member.none? && Forum.none? && MoveReceipt.none?

source = "film-club"
size = BoardMove::MailItem::MAX_RECIPIENTS
stamp = 2.days.ago.to_i
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
Dir.mktmpdir do |tmp|
  input = Pathname.new(tmp).realpath.join("input").tap { |path| path.mkdir(0o700) }
  output = input.dirname.join("output").tap { |path| path.mkdir(0o700) }
  addresses = (2..size + 1).map do |id|
    { "member" => id, "blind" => true, "via_group" => true, "kept" => true, "read" => id.even?,
      "inbox" => false, "labels" => ["旅" * 94 + id.to_s] }
  end

  BoardMove::Package.new(input).write("phpbb33") do |out|
    BoardTransfer.new_file(out.discussions) do |file|
      posts = BoardTransfer::Writer.new(file, "phpbb33")
      posts.add("forum", id: 1, name: "Film")
      posts.add("topic", id: 1, title: "Test", pinned: false, locked: false)
      posts.add("post", id: 1, author: 1, name: "Member1", body: "First post", time: stamp)
      posts.finish
    end
    out.add("section", id: 1, name: "Club", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    1.upto(size + 1) do |id|
      out.add("member", id: id, name: "Member#{id}", time: stamp, signature: "", status: "active")
    end
    out.add("access_group", id: 8, table: "groups", name: "Field trip", data: {})
    out.add("mail_item", id: 1, sender: 1, sent: true, subject: "Cameras", body: "Trip details", time: stamp,
      groups: [{ "id" => 8, "blind" => true }], recipients: addresses)
  end

  trial = BoardMove::Import.new(input, source: source)
  trial.run
  raise "Trial residue" if Member.exists? || ImportedMailFolder.exists? || ImportedMessage.exists?
  resume = -> { BoardMove::StagedImport.new(input, source: source) }
  catch(:stop) do
    resume.call.resume!(apply: trial.approval, batch_size: 1) { throw :stop }
  end
  raise "Premature delivery" unless MoveCheckpoint.exists? && ImportedMessage.none?
  resume.call.resume!(apply: trial.approval, batch_size: 1)
  raise "Incomplete move" if MoveCheckpoint.exists? || ImportedMailFolder.count != size || ImportedRecipient.count != size
  raise "Changed permissions" unless BoardMove::AccessCheck.new(input, source: source).run[:ok]

  %w[Member1 Member2].each do |handle|
    io = PersonalArchive.new(Member.find_by!(name: handle)).build
    begin
      Zip::File.open_buffer(io.read) do |zip|
        message = zip.read("data.jsonl").lines.map { |line| JSON.parse(line) }.select { |row| row["type"] == "imported_mail" }.sole
        if handle == "Member1"
          raise "Expanded recipients" unless message["addresses"].empty? && message["groups"].sole["name"] == "Field trip" && !message.key?("labels")
        else
          raise "Cross-user metadata" unless message["addresses"].sole["name"] == handle &&
            message.fetch("labels") == addresses.first["labels"] && !message.key?("groups")
        end
      end
    ensure
      io.close
    end
  end

  BoardMove::Export.run(output)
  names = Member.pluck(:id, :name).to_h
  records = []
  BoardMove::Package.new(output).each { |record| records << record if record["type"] == "mail_item" }
  actual = records.sole.fetch("recipients").map do |copy|
    copy.merge("member" => Integer(names.fetch(copy["member"]).delete_prefix("Member")))
  end
  raise "Lost or changed deliveries" unless actual == addresses
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  puts "#{size} private deliveries, rehearsal, interruption, resume, access check, personal downloads and re-export passed in #{elapsed.round(2)}s"
end
