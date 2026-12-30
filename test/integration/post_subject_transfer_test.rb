require "test_helper"

class PostSubjectTransferTest < ActionDispatch::IntegrationTest
  setup do
    @root = Pathname.new(Dir.mktmpdir("post-subject")).realpath
    @path = @root.join("discussions.jsonl")
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "a distinct heading, an explicitly empty one and a legacy omission survive a move" do
    values = [nil, "Bridge & print <edition>", "", "山" * 255]
    write_discussion(values)
    trial = BoardTransfer::Import.new(@path, source: "walks")
    assert_no_difference "Post.count" do
      trial.run
    end
    BoardTransfer::Import.new(@path, source: "walks").run(apply: trial.approval)
    topic = Topic.sole
    assert_equal values, topic.posts.order(:id).pluck(:subject)
    assert_equal "Holiday", topic.title
    assert_empty PostSearch.new(nil, q: "Bridge").posts

    topic.forum.update!(access_mode: "public")
    post = topic.posts.find_by!(subject: values.second)
    assert_equal [post], PostSearch.new(nil, q: "Bridge").posts.to_a
    get search_path(q: "edition")
    assert_response :ok
    assert_select ".post-subject", text: values.second
    assert_select ".post-subject edition", count: 0
    topic.update!(title: "Spring trip")
    PostSearch::Index.rebuild!
    assert_equal [post], PostSearch.new(nil, q: "Spring edition").posts.to_a

    copy = @root.join("return.jsonl")
    BoardTransfer::Export.run(copy)
    returned = []
    BoardTransfer::Reader.new(copy).each { |row| returned << row if row["type"] == "post" }
    assert_equal values, returned.pluck("subject")
    refute returned.first.key?("subject")
    post.update_column(:subject, "Rescheduled")
    assert_empty PostSearch.new(nil, q: "edition").posts
    assert_equal [post], PostSearch.new(nil, q: "Rescheduled").posts.to_a
    post.update_column(:removed_at, Time.current)
    assert_empty PostSearch.new(nil, q: "Rescheduled").posts
  end

  test "neither direction accepts malformed headings, including a correctly checksummed file" do
    write_discussion(["replacement"])
    template = @path.readlines
    [nil, 2, {}, [], "x" * 256, "ab\ncd", "ab\r", "a\0b", "\u2028", "\u007f"].each do |bad|
      assert_raises(BoardTransfer::Invalid) do
        BoardTransfer::Writer.new(StringIO.new, "rubyboard").add("post", id: 1, name: "Author", body: "Hi", subject: bad)
      end
      lines = template.dup
      lines[-2] = JSON.generate(JSON.parse(lines[-2]).merge("subject" => bad)) + "\n"
      digest = Digest::SHA256.hexdigest(lines[0...-1].join)
      lines[-1] = JSON.generate(JSON.parse(lines.last).merge("sha256" => digest)) + "\n"
      @path.write(lines.join)
      assert_raises(BoardTransfer::Invalid) { BoardTransfer::Reader.new(@path).each { |_| } }
    end
  end

  private

  def write_discussion(subjects)
    BoardTransfer.new_file(@path) do |out|
      writer = BoardTransfer::Writer.new(out, "phpbb33")
      writer.add("forum", id: 1, name: "News")
      writer.add("topic", id: 1, title: "Holiday", pinned: false, locked: false)
      subjects.each_with_index do |subject, i|
        fields = subject.nil? ? {} : { subject: subject }
        writer.add("post", id: i + 1, name: "Hiker", author: 7, time: 100 + i, body: "Hello #{i}", **fields)
      end
      writer.finish
    end
  end
end
