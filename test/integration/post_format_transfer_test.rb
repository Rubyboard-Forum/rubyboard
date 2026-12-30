require "test_helper"

class PostFormatTransferTest < ActiveSupport::TestCase
  EXAMPLES = [
    ["plain", "[b]Tags in a manual[/b]\n[quote author=Ben link=topic=13.msg12#msg12 date=32]literal[/quote]"],
    ["markdown", "**Été**\n\n[quote author=Tom]An example[/quote]"],
    ["bbcode", "Normal [b]bold[/b]"]
  ].freeze

  setup do
    @root = Pathname.new(Dir.mktmpdir("post-formats-")).realpath
    @stamp = 2.days.ago.to_i
    @previous_key = ENV["HISTORY_KEY_FILE"]
    key = @root.join("key")
    BoardMove::HistoryCipher.generate(key)
    ENV["HISTORY_KEY_FILE"] = key.to_s
  end

  teardown do
    ENV["HISTORY_KEY_FILE"] = @previous_key
    FileUtils.remove_entry_secure(@root.to_s)
  end

  test "a format-only recovery uses its own authenticated footer and restores the three editor modes" do
    returned = package("smf21")
    original = package("rubyboard")
    trial = BoardMove::Import.new(returned, source: "workshop")
    assert_no_difference %w[Post.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::Import.new(returned, source: "workshop").run(apply: trial.approval)
    assert_equal EXAMPLES, Post.order(:id).pluck(:markup, :body)
    refute_includes PostMarkup.render(*EXAMPLES[0].reverse), "<strong>"
    assert_includes PostMarkup.render(*EXAMPLES[1].reverse), "<strong>Été</strong>"
    assert_includes PostMarkup.render(*EXAMPLES[2].reverse), "<strong>bold</strong>"
    assert_equal 3, MoveReceipt.sole.retained("post_format")
    exported = folder
    BoardMove::Export.run(exported)
    [returned, exported].each do |copy|
      result = BoardMove::ContentComparison.compare(original, copy)
      assert_equal({ matched: 3, added: 0, missing: 0 }, result.dig(:comparisons, "post_format"))
      assert_equal 3, result.dig(:comparisons, "post", :matched)
    end
  end

  test "a change of format alone shows up even when every post body matches" do
    original = package("rubyboard")
    altered = package("smf21") { |row| row[:markup] = "plain" if row[:post] == 2 }
    diff = BoardMove::ContentComparison.compare(original, altered)
    assert_not diff[:exact_content]
    assert_equal({ matched: 2, added: 1, missing: 1 }, diff.dig(:comparisons, "post_format"))
    assert_equal({ matched: 3, added: 0, missing: 0 }, diff.dig(:comparisons, "post"))
    assert_not_includes JSON.generate(diff), "Été"
  end

  test "staged resume restores original formats on both sides of the checkpoint" do
    path = package("smf20")
    trial = BoardMove::Import.new(path, source: "old")
    trial.run
    staged = -> { BoardMove::StagedImport.new(path, source: "old") }
    assert_raises(Interrupt) do
      staged.call.resume!(apply: trial.approval, batch_size: 1) { |index| raise Interrupt if index == 3 }
    end
    assert_equal EXAMPLES.first, Post.pluck(:markup, :body).sole
    staged.call.resume!(apply: trial.approval, batch_size: 2)
    assert_equal EXAMPLES, Post.order(:id).pluck(:markup, :body)
    assert_equal 3, MoveReceipt.sole.retained("post_format")
    assert_empty MoveCheckpoint.all
  end

  test "missing history, a wrong key and a changed authenticated entry are rejected" do
    path = package("mybb18")
    original_key = ENV.delete("HISTORY_KEY_FILE")
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "old").run }
    other_key = @root.join("other-key")
    BoardMove::HistoryCipher.generate(other_key)
    ENV["HISTORY_KEY_FILE"] = other_key.to_s
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "old").run }
    ENV["HISTORY_KEY_FILE"] = original_key
    file = path.join("records.jsonl")
    lines = file.readlines
    entry = lines.find { |line| line.include?('"type":"post_format"') }
    entry.sub!('"markup":"plain"', '"markup":"markdown"')
    lines[-1] = JSON.generate(sha256: Digest::SHA256.hexdigest(lines[0...-1].join)) + "\n"
    file.write(lines.join)
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "old").run }
    assert_empty Post.all
  end

  test "each returned format belongs to one exact public post" do
    [{ markup: "html" }, { post: 9 }, { post: 2 }, { body_sha256: "f" * 64 }, { extra: "unused" }].each do |change|
      malformed = package("phpbb32") { |row| row.merge!(change) if row[:post] == 1 }
      assert_raises(BoardMove::Invalid, change.inspect) do
        BoardMove::Import.new(malformed, source: "old").run
      end
      assert_raises(BoardMove::Invalid) { BoardMove::ContentComparison.compare(malformed, malformed) }
      assert_empty Post.all
    end
  end

  test "a native-only package still normalizes quotes and ignores an unverified discussion markup field" do
    path = package("smf21", formats: false)
    ENV.delete("HISTORY_KEY_FILE")
    trial = BoardMove::Import.new(path, source: "old")
    trial.run
    BoardMove::Import.new(path, source: "old").run(apply: trial.approval)
    assert_equal "bbcode", Post.first.markup
    assert_includes Post.first.body, "[quote=Ben]"
    assert_not_includes Post.first.body, "link=topic"
    assert_equal 0, MoveReceipt.sole.retained("post_format")
  end

  private

  def folder
    @root.join(SecureRandom.hex(5)).tap { |dir| dir.mkdir(0o700) }
  end

  def package(engine, formats: true)
    path = folder
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 1, name: "Gallery")
        writer.add("topic", id: 1, title: "Lakeside walk", pinned: false, locked: false)
        EXAMPLES.each_with_index do |(markup, body), index|
          fields = { id: index + 1, author: 1, name: "Marta", time: @stamp + index, body: body }
          fields[:markup] = markup if engine == "rubyboard" || !formats
          writer.add("post", **fields)
        end
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Marta", time: @stamp, signature: "", status: "active")
      next if engine == "rubyboard" || !formats
      EXAMPLES.each_with_index do |(markup, body), index|
        row = { post: index + 1, markup: markup, body_sha256: Digest::SHA256.hexdigest(body) }
        yield row if block_given?
        out.add("post_format", **row)
      end
    end
    path
  end
end
