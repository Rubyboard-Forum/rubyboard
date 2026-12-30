require "test_helper"

class PostControlTransferTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("post-control-")).realpath
    @stamp = 2.days.ago.to_i
    @fields = BoardMove::PostControls::DEFAULTS
    @rows = [11, 12, 13, 14].to_h { |id| [id, @fields.dup] }
    @rows[11]["edit_locked"] = true
    @rows[12].merge!("counted" => false, "show_signature" => false)
    @rows[13]["reply_to"] = 14
    @rows[14]["reply_to"] = 12
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a dry run rolls back and the approved copy retains individual settings and reordered links" do
    path = package
    trial = BoardMove::Import.new(path, source: "camera")
    assert_no_difference %w[Post.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::Import.new(path, source: "camera").run(apply: trial.approval)
    verify_restored
    restored = folder
    BoardMove::Export.run(restored)
    result = BoardMove::ContentComparison.compare(path, restored)
    assert_equal({ matched: 4, missing: 0, added: 0 }, result.dig(:comparisons, "post_control"))
    assert_equal({ matched: 2, missing: 0, added: 0 }, result.dig(:comparisons, "post_reply"))
  end

  test "a restart remaps links across the checkpoint and verifies already imported flags" do
    path = package
    trial = BoardMove::Import.new(path, source: "camera")
    trial.run
    staged = -> { BoardMove::StagedImport.new(path, source: "camera") }
    assert_raises(Interrupt) do
      staged.call.resume!(apply: trial.approval, batch_size: 1) { |index| raise Interrupt if index == 6 }
    end
    assert Post.first.edit_locked?
    assert_equal 3, Post.count
    assert_empty Post.where.not(reply_to_id: nil)
    Post.first.update_column(:edit_locked, false)
    assert_raises(BoardMove::Invalid) { staged.call.resume!(apply: trial.approval) }
    assert_empty MoveReceipt.all
    assert_equal 3, Post.count
    Post.first.update_column(:edit_locked, true)
    staged.call.resume!(apply: trial.approval)
    assert_empty MoveCheckpoint.all
    verify_restored
  end

  test "earlier private copies default to ordinary posts" do
    path = package([])
    trial = BoardMove::Import.new(path, source: "camera")
    trial.run
    BoardMove::Import.new(path, source: "camera").run(apply: trial.approval)
    assert_equal [[false, true, true, nil]], Post.distinct.pluck(:edit_locked, :counted, :show_signature, :reply_to_id)
    assert_equal 0, MoveReceipt.sole.retained("post_control")
  end

  test "duplicate records, missing posts, foreign topics, loops and invalid booleans stop before inserting" do
    invalid = [
      @rows.to_a + [[11, @fields]], [[999, @fields]], [[12, @fields.except("counted")]],
      [[12, @fields.merge("hidden" => 1)]], [[13, @fields.merge("counted" => 1)]],
      [[12, @fields.merge("reply_to" => 12)]], [[12, @fields.merge("reply_to" => 0.0)]],
      [[12, @fields.merge("reply_to" => 11)]], [[12, @fields.merge("reply_to" => 100)]],
      @rows.merge(12 => @fields.merge("reply_to" => 13))
    ]
    invalid.each do |rows|
      path = package(rows)
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "camera").run }
      assert_raises(BoardMove::Invalid) { BoardMove::ContentComparison.compare(path, path) }
      assert_empty Post.all
    end
  end

  test "individual flag and parent changes are visible without revealing post text" do
    original = package
    @rows[13]["reply_to"] = 12
    @rows[11]["edit_locked"] = false
    changed = BoardMove::ContentComparison.compare(original, package)
    assert_not changed[:exact_content]
    assert_equal({ matched: 3, missing: 1, added: 1 }, changed.dig(:comparisons, "post_control"))
    assert_equal({ matched: 1, missing: 1, added: 1 }, changed.dig(:comparisons, "post_reply"))
    assert_equal 4, changed.dig(:comparisons, "post", :matched)
    assert_not_includes JSON.generate(changed), "Film stock"
  end

  test "cycle detection handles a long chain leading to a short loop" do
    links = (1..50_000).to_h { |id| [id, id + 1] }
    links[50_001] = 50_000
    loops = []
    BoardMove::PostControls.cycles(links) { |cycle| loops << cycle }
    assert_equal [[50_000, 50_001]], loops
  end

  test "protected controls have a single owner, a typed native baseline and an exact parent identity" do
    data = @rows[14].merge("identity" => "a" * 64, "parent_identity" => "b" * 64,
      "written" => JSON.generate("reply_to" => 12, "show_signature" => false))
    fields = { "kind" => "post_control", "table" => "post_controls", "id" => 14, "time" => 0, "post" => 14, "data" => data }
    valid = BoardMove::HistoryRecord.build(fields, engine: "mybb18", origin: "c" * 32)
    assert_equal data, valid.fetch("data")
    [{ "expires" => 1 }, { "post" => 12 }, { "engine" => "smf21" }, { "actor" => 1 },
      { "data" => data.except("parent_identity") }, { "data" => data.merge("reply_to" => 14) },
      { "data" => data.merge("written" => "null") }, { "data" => data.merge("written" => "{") },
      { "data" => data.merge("written" => '{"show_signature":true}') },
      { "data" => data.merge("written" => '{"reply_to":12.0}') },
      { "data" => data.merge("written" => '{"reply_to":13}') }].each do |change|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(valid.merge(change)) }
    end
    writer = BoardMove::Package.new(folder)
    assert_raises(BoardMove::Invalid) { writer.add_history(valid, preserved: true) }
  end

  private

  def verify_restored
    posts = Post.order(:id).to_a
    assert_equal 4, posts.size
    assert_equal [true, false, false, false], posts.map(&:edit_locked)
    assert_equal [true, false, true, true], posts.map(&:counted)
    assert_equal [true, false, true, true], posts.map(&:show_signature)
    assert_equal [nil, nil, posts[3].id, posts[1].id], posts.map(&:reply_to_id)
    stats = MoveReceipt.sole.outcomes.fetch("post_control")
    assert_equal [4, 4, 0, 0, 1, 1, 1, 2], stats.values_at("received", "retained", "skipped", "held", "locked", "uncounted", "signature_hidden", "linked")
  end

  def folder
    @root.join(SecureRandom.hex(5)).tap { |dir| dir.mkdir(0o700) }
  end

  def package(rows = @rows)
    path = folder
    BoardMove::Package.new(path).write("rubyboard") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "rubyboard")
        writer.add("forum", id: 1, name: "Photography")
        [11, 12, 13, 14].each do |id|
          writer.add("topic", id: id, title: "Film stock #{id}", pinned: false, locked: false) if id < 13
          writer.add("post", id: id, body: "Film stock discussion #{id}", author: 1, name: "Marta", time: @stamp + id, markup: "plain")
        end
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Marta", time: @stamp, signature: "", status: "active")
      rows.each { |id, fields| out.add("post_control", post: id, **fields) }
    end
    path
  end
end
