require "test_helper"

class PostLikeTransferTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("post-thanks-")).realpath
    @time = 3.days.ago.to_i
    @like = { post: 49, member: 25, time: @time + 1 }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "an old unknown date stays zero and disabled accounts retain likes without notifications or public display" do
    path = package([@like, @like.merge(member: 26, time: 0)])
    trial = BoardMove::Import.new(path, source: "camera")
    assert_no_difference %w[Member.count Post.count PostThank.count Alert.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::Import.new(path, source: "camera").run(apply: trial.approval)
    assert_not BoardSetting.current.post_thanks_enabled?
    assert_equal 2, MoveReceipt.sole.retained("post_like")
    assert_empty Alert.all
    assert_equal [["Ben", @time + 1], ["Nora", 0]], PostThank.order(:member_id).map { |like| [like.member.name, like.created_at.to_i] }
    assert_equal [Post.sole.id], PostThank.distinct.pluck(:post_id)
    exported = folder
    BoardMove::Export.run(exported)
    diff = BoardMove::ContentComparison.compare(path, exported)
    assert_equal({ matched: 2, missing: 0, added: 0 }, diff.dig(:comparisons, "post_like"))
    assert_not Member.find_by!(name: "Ben").login_allowed?
    Post.sole.update_column(:removed_at, Time.current)
    rows = []
    BoardMove::PostLikeArchive.export(collector(rows))
    assert_empty rows
  end

  test "the import rejects self, guest, missing, duplicate and malformed reactions" do
    [[@like, @like.merge(time: @time + 2)], [@like.merge(post: 2)], [@like.merge(member: 5)],
     [@like.merge(member: 24)], [@like.merge(member: 27)], [@like.merge(time: -1)],
     [@like.merge(time: 1.day.from_now.to_i)], [@like.merge(value: true)], [@like.merge(member: "25")]].each do |rows|
      path = package(rows)
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "camera").run }
      assert_raises(BoardMove::Invalid) { BoardMove::ContentComparison.compare(path, path) }
    end
    assert_empty PostThank.all
  end

  test "a different timestamp or account is not an exact comparison" do
    first = package([@like])
    [@like.merge(time: @time + 2), @like.merge(member: 26)].each do |like|
      diff = BoardMove::ContentComparison.compare(first, package([like]))
      assert_not diff[:exact_content]
      assert_equal({ matched: 0, missing: 1, added: 1 }, diff.dig(:comparisons, "post_like"))
      assert_equal({ matched: 1, missing: 0, added: 0 }, diff.dig(:comparisons, "post"))
    end
  end

  test "a personal archive contains only my thanks and my links to currently visible posts" do
    member = create_member
    other = create_member(name: "neighbour")
    forum = Forum.create!(category: Category.create!(name: "Club"), name: "Discussion")
    topic = forum.start_topic(other, "Film", "Their private words")
    parent = topic.posts.first
    child = topic.posts.create!(member: member, body: "A question", reply_to: parent, edit_locked: true, show_signature: false)
    PostThank.create!(post: parent, member: member)
    PostThank.create!(post: child, member: other)
    rows = data_for(member)
    like = rows.select { |row| row["type"] == "post_like" }.sole
    assert_equal %w[created_at post_id type], like.keys.sort
    assert_equal parent.id, like["post_id"]
    own = rows.select { |row| row["type"] == "post" }.sole
    assert_equal [parent.id, true, true, false], own.values_at("reply_to_id", "counted", "edit_locked", "show_signature")
    assert_not_includes JSON.generate(rows), "Their private words"
    parent.update_column(:removed_at, Time.now.utc)
    rows = data_for(member)
    assert_not rows.any? { |row| row["type"] == "post_like" || row.key?("reply_to_id") }
  end

  private

  def data_for(member)
    file = PersonalArchive.new(member).build
    Zip::File.open_buffer(StringIO.new(file.read)) { |zip| return zip.read("data.jsonl").lines.map { |line| JSON.parse(line) } }
  ensure
    file&.close
  end

  def collector(rows)
    Object.new.tap { |sink| sink.define_singleton_method(:add) { |kind, **row| rows << [kind, row] } }
  end

  def folder
    @root.join(SecureRandom.hex(5)).tap { |dir| dir.mkdir(0o700) }
  end

  def package(rows)
    path = folder
    BoardMove::Package.new(path).write("smf21") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        writer = BoardTransfer::Writer.new(file, "smf21")
        writer.add("forum", id: 8, name: "Photography")
        writer.add("topic", id: 32, title: "Lenses", pinned: false, locked: false)
        writer.add("post", id: 49, body: "An old lens", author: 24, name: "Marta", time: @time)
        writer.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 8, section: 1, parent: 0, position: 1, description: "", access: "staff")
      rows.each { |fields| out.add("post_like", **fields) }
      %w[Marta Ben Nora Visitor].each_with_index do |name, index|
        out.add("member", id: index + 24, name: name, time: @time, signature: "", status: index == 3 ? "guest" : "active")
      end
    end
    path
  end
end
