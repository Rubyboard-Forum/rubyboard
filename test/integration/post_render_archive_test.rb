require "test_helper"

class PostRenderArchiveTest < ActiveSupport::TestCase
  EXAMPLE = "[quote=\"Cam\" post_id=14 time=20 user_id=22]A manual for [b]bold[/b][/quote] :) https://example.com".freeze
  CHOICES = { "engine" => "phpbb33", "fields" => {
    "enable_bbcode" => 0, "enable_smilies" => 0, "enable_magic_url" => 0,
    "bbcode_uid" => "k9baz37n", "bbcode_bitfield" => "QA==" } }.freeze

  setup do
    @root = Pathname.new(Dir.mktmpdir("post-rendering-")).realpath
    @stamp = 2.days.ago.to_i
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "disabled native BBCode keeps the original quote header literal and the archive keeps parser fields" do
    original = package
    trial = move(original)
    assert_no_difference %w[Member.count Post.count MoveReceipt.count] do
      trial.run
    end
    move(original).run(apply: trial.approval)
    first, second = Post.order(:id).to_a
    assert_equal "plain", first.markup
    assert_equal EXAMPLE, first.body
    assert_not_includes PostMarkup.render(first.body, first.markup), "<strong>"
    assert_equal CHOICES, first.render_source
    assert_not_includes first.render_source_before_type_cast, "k9baz37n"
    assert_not first.smileys_enabled?
    assert_not first.auto_links_enabled?
    assert_equal "bbcode", second.markup
    assert_includes second.body, "[quote=Cam]"
    assert_includes PostMarkup.render(second.body, second.markup), "<strong>bold</strong>"
    assert second.smileys_enabled?
    assert second.auto_links_enabled?
    assert_equal 2, MoveReceipt.sole.retained("post_render")
    returned = folder
    BoardMove::Export.run(returned)
    diff = BoardMove::ContentComparison.compare(original, returned)
    assert_equal({ matched: 2, missing: 0, added: 0 }, diff.dig(:comparisons, "post_render"))
    assert_equal 2, diff.dig(:comparisons, "post_format", :matched)
    assert_equal 2, diff.dig(:comparisons, "post", :matched)
    assert_not_includes JSON.generate(diff), "k9baz37n"
    later = move(returned, "second")
    later.run
    move(returned, "second").run(apply: later.approval)
    assert_equal CHOICES, Post.order(:id).third.render_source
    assert_equal [false, true, false, true], Post.order(:id).pluck(:smileys_enabled)
  end

  test "MyBB and SMF use opposite native switch values" do
    [["mybb18", "smilieoff", 1], ["smf20", "smileys_enabled", 0], ["smf21", "smileys_enabled", 0]].each do |engine, flag, off|
      input = package(engine: engine) do |rows|
        rows.each_with_index { |row, i| row[:source] = { "engine" => engine, "fields" => { flag => i.zero? ? off : 1 - off } } }
      end
      trial = move(input, engine)
      trial.run
      move(input, engine).run(apply: trial.approval)
      assert_equal [[false, true], [true, true]], Post.order(id: :desc).limit(2).pluck(:smileys_enabled, :auto_links_enabled).reverse
    end
  end

  test "current RubyBoard author mode takes precedence over old parser numbers" do
    input = package(engine: "rubyboard")
    trial = move(input)
    trial.run
    move(input).run(apply: trial.approval)
    assert_equal "markdown", Post.first.markup
    assert_not Post.first.auto_links_enabled?
    assert_not Post.first.smileys_enabled?
  end

  test "changing only one preference is visible in the content comparison" do
    changed = package { |rows| rows.first[:source]["fields"]["enable_magic_url"] = 1 }
    result = BoardMove::ContentComparison.compare(package, changed)
    assert_not result[:exact_content]
    assert_equal({ matched: 1, missing: 1, added: 1 }, result.dig(:comparisons, "post_render"))
    assert_equal 2, result.dig(:comparisons, "post_format", :matched)
    assert_equal 2, result.dig(:comparisons, "post", :matched)
  end

  test "resuming after a checkpoint checks previous switches instead of silently accepting changes" do
    path = package
    trial = move(path)
    trial.run
    staged = -> { BoardMove::StagedImport.new(path, source: "workshop") }
    assert_raises(Interrupt) do
      staged.call.resume!(apply: trial.approval, batch_size: 1) { |index| raise Interrupt if index == 3 }
    end
    first = Post.sole
    assert_not first.smileys_enabled?
    first.update_columns(smileys_enabled: true)
    assert_raises(BoardMove::Invalid) { staged.call.resume!(apply: trial.approval, batch_size: 2) }
    assert_empty MoveReceipt.all
    first.update_columns(smileys_enabled: false)
    staged.call.resume!(apply: trial.approval, batch_size: 2)
    assert_equal [false, true], Post.order(:id).pluck(:smileys_enabled)
    assert_equal 2, MoveReceipt.sole.retained("post_render")
  end

  test "unknown engine, ambiguous ID, missing post, mismatched fields and invalid parser values fail before write" do
    [
      ->(rows) { rows.first[:post] = 9 },
      ->(rows) { rows.first[:post] = 2 },
      ->(rows) { rows.first[:post] = 1.0 },
      ->(rows) { rows.first[:source]["engine"] = "rubyboard" },
      ->(rows) { rows.first[:source]["engine"] = "smf20" },
      ->(rows) { rows.first[:source]["fields"] = {} },
      ->(rows) { rows.first[:source]["fields"]["enable_bbcode"] = true },
      ->(rows) { rows.first[:source]["fields"]["enable_smilies"] = 2 },
      ->(rows) { rows.first[:source]["fields"]["enable_sig"] = 0 },
      ->(rows) { rows.first[:source]["fields"]["bbcode_uid"] = "k" * 9 },
      ->(rows) { rows.first[:source]["fields"]["bbcode_bitfield"] = "not encoded" },
      ->(rows) { rows.first[:source]["fields"]["bbcode_bitfield"] = "a" * 256 }
    ].each do |mutate|
      input = package(&mutate)
      assert_raises(BoardMove::Invalid) { move(input).run }
      assert_empty Post.all
      assert_empty Member.all
    end
  end

  private

  def move(directory, label = "workshop")
    BoardMove::Import.new(directory, source: label)
  end

  def folder
    @root.join(SecureRandom.hex(5)).tap { |directory| directory.mkdir(0o700) }
  end

  def package(engine: "phpbb33")
    path = folder
    BoardMove::Package.new(path).write(engine) do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, engine)
        writer.add("forum", id: 1, name: "Gallery")
        writer.add("topic", id: 1, title: "Lakeside walk", pinned: false, locked: false)
        2.times do |i|
          mode = engine == "rubyboard" ? { markup: "markdown" } : {}
          writer.add("post", id: i + 1, author: 1, name: "Marta", time: @stamp + i, body: EXAMPLE, **mode)
        end
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Marta", time: @stamp, signature: "", status: "active")
      enabled = CHOICES.deep_dup
      enabled["fields"].merge!("enable_bbcode" => 1, "enable_smilies" => 1, "enable_magic_url" => 1)
      rows = [{ post: 1, source: CHOICES.deep_dup }, { post: 2, source: enabled }]
      yield rows if block_given?
      rows.each { |row| out.add("post_render", **row) }
    end
    path
  end
end
