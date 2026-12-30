require "test_helper"

class SmfIconLinksTest < ActiveSupport::TestCase
  class Forum
    attr_accessor :slug, :actor, :topic
    Result = Struct.new(:rows)

    def table_names = %w[boards topics messages members]

    def query(sql)
      rows = case sql
      when /information_schema.columns/
        %w[id_msg id_topic id_board id_member poster_time poster_name approved icon
          id_first_msg id_redirect_topic redirect date_registered member_name].map { |name| [name] }
      when /SELECT p.id_msg,p.id_member/
        [[15, 9, 100, "", 9, 80, actor || "Nina"]]
      when /SELECT m.id_msg,m.id_topic/
        [[15, topic || 7, 2, slug || "moon"]]
      else
        raise "Unexpected SQL"
      end
      Result.new(rows)
    end
  end

  class History
    attr_accessor :icon_pairs, :prepared
    def initialize
      @icon_pairs = []
      @prepared = true
    end

    def prepared? = prepared

    def save_icon_pair(post, topic, data)
      fields = { "kind" => "smf_icon_pair", "table" => "messages", "id" => post, "topic" => topic,
        "post" => post, "time" => 100, "data" => data }
      icon_pairs << BoardMove::HistoryRecord.build(fields, engine: "smf21", origin: "a" * 32)
    end
  end

  setup do
    @forum = Forum.new
    @history = History.new
    @issues = []
    @entries = {}
    %w[moon sun].each_with_index do |name, index|
      id = index + 10
      fields = { "kind" => "icon", "id" => id, "label" => name, "forum" => 2 }
      @entries[["icon", id]] = BoardMove::NativeArtwork::Entry.new(
        fields: fields, bytes: name, variants: {}, path: "Themes/default/images/post/#{name}.png")
    end
  end

  test "a topic icon alone does not invent an assignment to the first post, and vice versa" do
    %w[post topic].each do |kind|
      @history = History.new
      writer = links
      writer.request(15, 7, kind, 10)
      writer.save(@history, @entries)
      assert_equal 1, @history.icon_pairs.size
      reader = recover
      assert_equal 10, reader.original(kind, kind == "post" ? 15 : 7, 10)
      assert_nil reader.original("post", 15, 10) if kind == "topic"
      assert_nil reader.original("topic", 7, 10) if kind == "post"
      assert_equal 10, reader.original("post", 16, 10)
    end
  end

  test "distinct original assignments survive either request order" do
    %w[topic post].permutation.each do |order|
      @history = History.new
      writer = links
      order.each { |kind| writer.request(15, 7, kind, kind == "topic" ? 11 : 10) }
      writer.save(@history, @entries)
      reader = recover
      assert_equal 11, reader.original("topic", 7, 10)
      assert_equal 10, reader.original("post", 15, 10)
      assert_equal 12, reader.original("topic", 7, 12)
    end
  end

  test "a changed author, first post, image, native icon or excluded topic wins on return" do
    writer = links
    writer.request(15, 7, "post", 10)
    writer.request(15, 7, "topic", 11)
    writer.save(@history, @entries)
    assert_equal 10, recover(topics: Set.new).original("topic", 7, 10)
    assert_equal 10, recover(posts: Set.new).original("topic", 7, 10)
    @forum.actor = "Other"
    assert_equal 10, recover.original("topic", 7, 10)
    @forum.actor = nil
    @forum.topic = 12
    assert_equal 10, recover.original("topic", 7, 10)
    @forum.topic = nil
    @forum.slug = "sun"
    assert_equal 11, recover.original("topic", 7, 11)
    @forum.slug = nil
    @entries.fetch(["icon", 11]).bytes = "replaced"
    assert_equal 10, recover.original("topic", 7, 10)
    assert_equal 6, @issues.count { |_, _, notice| notice.include?("changed") }
  end

  test "identical assignments and an unprepared archive store nothing" do
    writer = links
    writer.request(15, 7, "post", 10)
    writer.request(15, 7, "topic", 10)
    writer.save(@history, @entries)
    assert_empty @history.icon_pairs
    assert_empty @issues
    @history.prepared = false
    writer.request(15, 7, "post", 10)
    writer.save(@history, @entries)
    assert_empty @history.icon_pairs
    assert @issues.last.last.include?("original transfer")
  end

  test "malformed and duplicated history cannot change the selected link" do
    writer = links
    writer.request(15, 7, "post", 10)
    writer.save(@history, @entries)
    row = @history.icon_pairs.first
    [row.merge("engine" => "mybb18"), row.merge("post" => 99), row.merge("topic" => 99),
      row.merge("data" => row["data"].merge("topic_icon" => -1))].each do |changed|
      assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(changed) }
    end
    @history.icon_pairs << row
    assert_raises(BoardMove::Invalid) { recover }
  end

  private

  def links = BoardMove::SmfIconLinks.new(@forum, "smf21", issue: ->(*args) { @issues << args })

  def recover(posts: Set[15], topics: Set[7])
    links.tap { |reader| reader.recover(@history, @entries, posts: posts, topics: topics) }
  end
end
