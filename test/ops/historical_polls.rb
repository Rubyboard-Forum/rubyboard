#!/usr/bin/env ruby
# Run against a new disposable native fixture with its optional voter-log
# table installed. It exercises private native writes and return reads.
require "tmpdir"
require "open3"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"

abort "Set DISPOSABLE_TEST=yes for an empty disposable fixture" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
abort "Unknown native profile" unless BoardMove::ENGINES.include?(engine)


def bridge(engine, action, path, apply: nil)
  command = File.expand_path("../../bin/forum-move", __dir__)
  out, err, status = Open3.capture3({ "OFFLINE_COPY" => "yes", "APPLY" => apply }, command, action, engine, path.to_s)
  raise err unless status.success?
  out
end

Dir.mktmpdir("historical-polls") do |dir|
  input, returned = %w[input returned].map { |name| Pathname.new(dir).join(name).tap { |path| path.mkdir(0o700) } }
  stamp = Time.now.to_i - 60
  options = (1..12).map { |i| "Option #{i} café & #{'z' * 150}" }
  totals = [3, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
  poll_records = [
    { topic: 1, question: "Long historical question #{'q' * 160}", options: options, counts: totals, max_choices: 2, guest_voters: 1 },
    { topic: 2, question: "Long label", options: ["w" * 300, "Other"], counts: [1, 2] },
    { topic: 3, question: "Large totals", options: %w[One Two], counts: [70_000, 1] },
    { topic: 4, question: "q" * 225, options: %w[Yes No], counts: [0, 0] }
  ]
  package = BoardMove::Package.new(input)
  package.write("rubyboard") do |out|
    BoardTransfer.new_file(package.discussions) do |file|
      discussion = BoardTransfer::Writer.new(file, "rubyboard")
      discussion.add("forum", id: 1, name: "Poll transfers")
      poll_records.each do |record|
        id = record.fetch(:topic)
        discussion.add("topic", id: id, title: "Historical poll #{id}", pinned: false, locked: false)
        discussion.add("post", id: id, author: 1, name: "Author", body: "A discussion", time: stamp)
      end
      discussion.finish
    end
    out.add("section", id: 1, name: "Old club", position: 1)
    out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
    [[1,"Author","active"], [2,"Peer","active"], [3,"GuestHistory","guest"]].each do |id, name, status|
      out.add("member", id: id, name: name, time: stamp, signature: "", status: status)
    end
    poll_records.each { |record| out.add("poll", **record, time: stamp) }
    [[1,1], [1,12], [2,2], [3,1]].each { |member, choice| out.add("poll_ballot", topic: 1, member: member, choice: choice) }
  end
  review = bridge(engine, "write", input)
  digest = review[/APPLY=([0-9a-f]{64})/, 1] or raise "No rehearsal digest"
  bridge(engine, "write", input, apply: digest)
  bridge(engine, "read", returned)
  records = Hash.new { |hash, key| hash[key] = [] }
  BoardMove::Package.new(returned).each { |row| records[row["type"]] << row }
  discussions = {}
  BoardTransfer::Reader.new(returned.join("discussions.jsonl")).each do |row|
    discussions[row["title"]] = row["id"] if row["type"] == "topic"
  end
  first = records.fetch("poll").find { |row| row["topic"] == discussions.fetch("Historical poll 1") }
  raise "Long historical choices or totals changed" unless first && first["options"] == options && first["counts"] == totals
  members = records.fetch("member").to_h { |row| [row["id"], row["name"]] }
  choices = records.fetch("poll_ballot").select { |row| row["topic"] == first["topic"] }.map { |row| [members.fetch(row["member"]), row["choice"]] }.sort
  raise "Lost or inferred historical voters" unless choices == [["Author",1], ["Author",12], ["Peer",2]]
  if engine.start_with?("smf")
    raise "Anonymous aggregate lost" unless first["guest_voters"] == 1
    omitted = [2,3]
  elsif engine == "mybb18"
    omitted = [4]
  else
    omitted = []
  end
  poll_records.drop(1).each do |record|
    index = record.fetch(:topic)
    item = records.fetch("poll").find { |row| row["topic"] == discussions.fetch("Historical poll #{index}") }
    if omitted.include?(index)
      raise "Unrepresentable poll silently changed" if item
      raise "Missing poll omission issue" unless review.include?(%Q["kind":"poll","id":#{index}])
    else
      raise "Historical poll changed" unless item && item.values_at("question", "options", "counts") == record.values_at(:question, :options, :counts)
    end
  end
  puts "#{engine}: larger historical polls, exact totals and identifiable private ballots passed"
end
