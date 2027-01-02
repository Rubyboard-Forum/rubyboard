require "test_helper"

class DiscussionLayoutTest < ActionDispatch::IntegrationTest
  setup do
    @theme = BoardExtension.install!(BoardExtension.sample("night-shift"))
    @theme.switch!(true)
    @reader = create_member
    @author = create_member(name: "Mira")
    @host = create_member(name: "Host", role: "owner")
    @category = Category.create!(name: "Club")
    @forum = @category.forums.create!(name: "Projects")
    @topic = @forum.start_topic(@author, "Seaside", "Preparing a boat for May.")
    @reply = @topic.posts.create!(member: @host, body: "[b]Sails[/b] [spoiler]Hidden text[/spoiler]", markup: "bbcode")
    staff = @category.forums.create!(name: "Staff only", access_mode: "staff")
    staff.start_topic(@host, "Financial review", "Private notes").update!(pinned: true, board_pin: true)
  end

  test "extracts identify pins, locks and polls and can show custom status artwork" do
    @topic.update!(locked: true, pinned: true)
    Poll.create!(topic: @topic, member: @author, question: "When?", options: %w[May July])
    art = %w[locked pinned poll].index_with { Rails.root.join("test/fixtures/files/landscape.png").binread }
    @theme.configure!(settings: {}, artwork: art, remove: [], revision: @theme.revision)
    get board_theme_path(@theme)
    assert_response :success
    %w[lock pin poll].each { |icon| assert_includes response.body, ".discussion-#{icon}{" }
    get root_path
    assert_select ".discussion-lock[aria-label=?]", "Locked"
    assert_select ".discussion-pin[aria-label=?]", "Pinned"
    assert_select ".discussion-poll[aria-label=?]", "Poll"
  end

  test "the visitor sees formatted text without spoiler contents or a private discussion" do
    [root_path, forum_path(@forum), new_posts_path].each do |url|
      get url
      assert_response :success
      assert_select ".discussion-title a[href=?]", topic_path(@topic)
      assert_select ".discussion-excerpt", text: /Sails/
      assert_select ".discussion-activity a[href=?]", post_path(@reply)
      assert_select ".discussion-new", count: 0
      assert_no_match(/Private notes|Financial review|Staff only|Hidden text|\[b\]/, response.body)
    end
  end

  test "unread and muted forums, long replies and ignores follow reader settings" do
    quiet = @category.forums.create!(name: "For sale")
    quiet.start_topic(@host, "Vintage lens", "Mint condition")
    ForumMute.create!(member: @reader, forum: quiet)
    sign_in(@reader)
    get root_path
    assert_select ".discussion-new[href=?]", unread_topic_path(@topic)
    assert_select ".guide-forum a[href=?]", forum_path(quiet)
    assert_no_match(/Vintage lens|Mint condition/, response.body)
    @topic.posts.create!(member: @author, body: "A private joke")
    MemberIgnore.create!(member: @reader, ignored: @author)
    [root_path, forum_path(@forum)].each do |url|
      get url
      assert_select ".discussion-title a[href=?]", topic_path(@topic)
      assert_not_includes response.body, "A private joke"
    end
    @topic.posts.create!(member: @host, body: "A long sentence " * 540)
    get root_path
    assert_not_includes response.body, "A long sentence"
    get topic_path(@topic)
    finish_reading(@topic, @topic.posts)
    get root_path
    assert_select ".discussion-new[href=?]", unread_topic_path(@topic), count: 0
  end

  test "the pinned front page selects an actual visible opener and follows mutes and ignores" do
    press = BoardExtension.install!(BoardExtension.sample("press"))
    press.switch!(true)
    get root_path
    assert_select ".paper-header time"
    assert_select ".board-edition", count: 0
    @topic.update!(pinned: true)
    get root_path
    assert_select ".cover-story h2", text: "Seaside"
    assert_select ".cover-story p", text: /Preparing a boat/
    assert_no_match(/Private notes|Financial review/, response.body)
    sign_in(@reader)
    mute = ForumMute.create!(member: @reader, forum: @forum)
    get root_path
    assert_select ".board-edition", count: 0
    mute.destroy!
    ignore = MemberIgnore.create!(member: @reader, ignored: @author)
    get root_path
    assert_select ".board-edition", count: 0
    ignore.destroy!
    @topic.posts.first.update_column(:removed_at, Time.current)
    get root_path
    assert_select ".board-edition", count: 0
    assert_not_includes response.body, "Preparing a boat"
  end
end
