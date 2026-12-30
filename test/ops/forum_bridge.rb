#!/usr/bin/env ruby
# Explicit opt-in. This commits synthetic topics to ONE EMPTY TEST FORUM.
# Run outside bundler on a throwaway clone. See docs/members/transfers.md.
require "tmpdir"
require "open3"
require_relative "../../lib/board_transfer"

abort "Set DISPOSABLE_TEST=yes for a test database" unless ENV["DISPOSABLE_TEST"] == "yes"
engine = ARGV.fetch(0)
destination = Integer(ENV.fetch("TEST_FORUM"), 10)
abort "Expected a positive forum ID" unless destination.positive?

def bridge(engine, action, file, env = {}, failure: nil)
  command = File.expand_path("../../bin/forum-bridge", __dir__)
  out, err, result = Open3.capture3({ "APPLY" => nil, "FORUMS" => nil }.merge(env), command, action, engine, file.to_s)
  if failure
    raise "Expected failure #{failure.inspect}, got #{err}" unless !result.success? && err.include?(failure)
  else
    raise err unless result.success?
  end
  out
end

def contents(file)
  result = []
  BoardTransfer::Reader.new(file).each do |row|
    # Destination databases generate their own primary keys. Authors are
    # guest labels on the destination and are deliberately never linked by ID.
    result << row.except("id", "author") unless row["type"] == "forum"
  end
  result
end

Dir.mktmpdir("board-bridge") do |dir|
  input = File.join(dir, "test.jsonl")
  BoardTransfer.new_file(input) do |out|
    writer = BoardTransfer::Writer.new(out, "rubyboard")
    writer.add("forum", id: 8, name: "Club")
    writer.add("topic", id: 31, title: "Café & club", pinned: true, locked: true)
    252.times do |index|
      text = index.zero? ? "First [b]bold[/b]\n<script>sample</script> & 'ü' <br> &amp;" : "Reply #{index}"
      writer.add("post", id: 100 + index, name: index.even? ? "alice" : "bob",
        author: 1 + index % 2, time: 1_700_000_000 + index, body: text)
    end
    writer.add("topic", id: 32, title: "Another topic", pinned: false, locked: false)
    writer.add("post", id: 600, name: "bob", author: 2, time: 1_700_001_000, body: "A new line\nand another")
    writer.finish
  end
  config = { "MAP" => "8:#{destination}", "OFFLINE_COPY" => "yes" }
  result = bridge(engine, "write", input, config)
  approval = result[/APPLY=([0-9a-f]{64})/, 1] or raise "No approval digest"
  bridge(engine, "write", input, config.merge("APPLY" => "wrong"), failure: "changed")
  read = { "FORUMS" => destination.to_s }
  before = File.join(dir, "before.jsonl")
  bridge(engine, "read", before, read)
  raise "Rollback left content" unless contents(before).empty?
  confirmed = config.merge("APPLY" => approval)
  bridge(engine, "write", input, confirmed)
  bridge(engine, "write", input, confirmed, failure: "not empty")
  after = File.join(dir, "after.jsonl")
  bridge(engine, "read", after, read)
  raise "Content changed" unless contents(input) == contents(after)
  puts "#{engine} passed rollback, confirmation, replay rejection and 253-post comparison"
end
