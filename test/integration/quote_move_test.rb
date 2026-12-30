require "test_helper"

class QuoteMoveTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @header = %q{[quote="Ben" pid='9' dateline='123']}
    @body = "É [quote=Ben]Same[/quote] 山 #{@header}Same[/quote]"
    @column = @body.b.index(@header)
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "an old quote on a later post resolves in its own move and survives another move" do
    path = package("original")
    import(path, "first", staged: true)
    first = PostCitation.sole
    reference = ImportReference.find_by!(source: "first", kind: "post", original_id: 9)
    assert_equal reference.local_id, first.quoted_post_id
    assert_equal "Same", first.quoted_post.body
    assert_equal "É [quote=Ben]Same[/quote] 山 [quote=Ben]Same[/quote]", first.post.body
    assert_equal @column, first.byte_offset
    assert_equal 1, MoveReceipt.sole.retained("quote_ref")

    copy = folder("copy")
    assert_equal 1, BoardMove::Export.run(copy)["quote_ref"]
    import(copy, "second")
    second = PostCitation.where.not(id: first.id).sole
    assert_not_equal first.quoted_post_id, second.quoted_post_id
    assert_equal second.post.topic_id, second.quoted_post.topic_id
    assert_equal first.byte_offset, second.byte_offset
    second.post.topic.forum.update!(access_mode: "public")
    get topic_path(second.post.topic_id)
    assert_response :ok
    assert_select "#post-#{second.post_id} cite", 2
    assert_select "#post-#{second.post_id} cite a[href=?]", post_path(second.quoted_post_id), count: 1
    assert_select "cite a[href=?]", post_path(first.quoted_post_id), 0
    assert_equal "staff", first.post.topic.forum.reload.access_mode
  end

  test "missing targets, altered coordinates and invalid records cannot borrow an unrelated post" do
    import(package("prior"), "prior")
    [{ target: 80 }, { target: 10 }, { target: "9" }, { post: 222 }, { line: 2 },
      { column: 1 }, { column: -1 }, { body_sha256: "0" * 64 }, { extra: 0 }, { duplicate: true }].each_with_index do |details, i|
      path = package("invalid#{i}", **details)
      assert_no_difference %w[Post.count PostCitation.count MoveReceipt.count ImportReference.count] do
        assert_raises(BoardMove::Invalid, details.inspect) { BoardMove::Import.new(path, source: "next").run }
      end
    end
  end

  test "a declaration inside code leaves text only and is counted as skipped" do
    @body = "[code][quote=Ben]Example[/quote][/code]"
    @column = "[code]".bytesize
    import(package("code"), "example")
    assert_empty PostCitation.all
    assert_equal @body, Post.order(:id).last.body
    assert_equal 1, MoveReceipt.sole.outcomes.dig("quote_ref", "skipped")
  end

  test "edited posts cannot re-export stale citations" do
    import(package("before"), "before")
    post = PostCitation.sole.post
    post.update_column(:body, post.body + " More")
    assert_equal 0, BoardMove::Export.run(folder("after"))["quote_ref"]
  end

  private

  def import(directory, source, staged: false)
    trial = BoardMove::Import.new(directory, source: source)
    trial.run
    if staged
      assert_raises(RuntimeError) do
        BoardMove::StagedImport.new(directory, source: source).resume!(apply: trial.approval, batch_size: 1) do |index|
          raise "Stop after first post" if index == 3
        end
      end
      BoardMove::StagedImport.new(directory, source: source).resume!(apply: trial.approval, batch_size: 1)
    else
      BoardMove::Import.new(directory, source: source).run(apply: trial.approval)
    end
  end

  def folder(name) = @root.join(name).tap { |dir| dir.mkdir(0o700) }

  def package(name, duplicate: false, **overrides)
    path = folder(name)
    stamp = 5.days.ago.to_i
    BoardMove::Package.new(path).write("mybb18") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "mybb18")
        records.add("forum", id: 1, name: "Repair")
        records.add("topic", id: 2, title: "Handlebar washers", pinned: false, locked: false)
        records.add("post", id: 9, author: 1, name: "Ben", time: stamp, body: "Same")
        records.add("post", id: 10, author: 2, name: "Tom", time: stamp + 1, body: @body)
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 1, name: "Ben", time: stamp, signature: "", status: "active")
      out.add("member", id: 2, name: "Tom", time: stamp, signature: "", status: "active")
      digest = Digest::SHA256.hexdigest(BoardMove::LegacyMarkup.normalize(@body, "mybb18"))
      (duplicate ? 2 : 1).times do
        out.add("quote_ref", **{ post: 10, target: 9, line: 1, column: @column, body_sha256: digest }.merge(overrides))
      end
    end
    path
  end
end
