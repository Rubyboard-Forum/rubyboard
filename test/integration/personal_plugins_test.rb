require "test_helper"

class PersonalPluginsTest < ActionDispatch::IntegrationTest
  SLUGS = %w[watch-desk draft-shelf search-book last-visit].freeze

  setup do
    @reader = create_member
    @other = create_member(name: "other")
    category = Category.create!(name: "Club")
    @public = category.forums.create!(name: "Workbench")
    @private = category.forums.create!(name: "Committee", access_mode: "staff")
    @muted = category.forums.create!(name: "Off duty")
    @topic = @public.start_topic(@other, "Radio repair", "Opening")
    @reply = @topic.posts.create!(member: @other, body: "Second transmission")
    @secret = @private.start_topic(@other, "Committee plans", "Private material")
    @muted_topic = @muted.start_topic(@other, "Muted topic", "Quiet")
    @plugins = SLUGS.to_h do |slug|
      package = BoardExtension.install!(BoardExtension.sample(slug))
      package.switch!(true)
      [slug, package]
    end
  end

  test "panels are private, index only, and cannot be configured for guests" do
    get root_path
    assert_response :success
    @plugins.each_value { |package| assert_select "#room-#{package.id}", count: 0 }
    sign_in(@reader)
    get root_path
    @plugins.each_value { |package| assert_select "#room-#{package.id} .personal-desk", count: 1 }
    get forum_path(@public)
    @plugins.each_value { |package| assert_select "#room-#{package.id}", count: 0 }
    @plugins.each_value do |package|
      assert_raises(BoardExtension::Invalid) do
        package.configure!(settings: { "audience" => "everyone" }, artwork: {}, remove: [], revision: package.revision)
      end
      assert_raises(BoardExtension::Invalid) do
        package.configure!(settings: { "hook" => "forum_header" }, artwork: {}, remove: [], revision: package.revision)
      end
      assert_raises(BoardExtension::Invalid) do
        package.configure!(settings: { "lines" => 13 }, artwork: {}, remove: [], revision: package.revision)
      end
      assert_raises(BoardExtension::Invalid) do
        BoardExtension.validate_manifest!(package.manifest.merge("api" => 1))
      end
    end
  end

  test "subscriptions link to the first unread visible post and respect mutes and removals" do
    [@topic, @secret, @muted_topic].each do |topic|
      TopicFollow.create!(member: @reader, topic: topic, kind: "subscription")
    end
    ReadMark.create!(member: @reader, topic: @topic, post_id: @topic.posts.first.id)
    ForumMute.create!(member: @reader, forum: @muted)
    sign_in(@reader)
    get root_path
    id = @plugins.fetch("watch-desk").id
    assert_select "#room-#{id} a.personal-desk-title", text: @topic.title
    assert_select "#room-#{id} a[href=?]", post_path(@reply)
    assert_select "#room-#{id}", text: /Committee plans|Muted topic/, count: 0
    @reply.update_column(:removed_at, Time.current)
    get root_path
    assert_select "#room-#{id} .personal-desk-title", count: 0
    assert_select "#room-#{id} a[href=?]", subscriptions_path
  end

  test "working drafts stay private and link to writable destinations without revealing text" do
    own = make_draft(@reader, @public, "Private draft body", subject: "Private subject")
    reply = make_draft(@reader, @topic, "Private reply body")
    make_draft(@other, @public, "Other person's draft")
    make_draft(@reader, @secret, "Inaccessible draft")
    make_draft(@reader, @muted, "Muted draft")
    make_draft(@reader, @private, "Private forum draft")
    make_draft(@reader, @public, "Expired draft", imported: true, expires_at: 1.day.ago)
    ForumMute.create!(member: @reader, forum: @muted)
    sign_in(@reader)
    get root_path
    id = @plugins.fetch("draft-shelf").id
    assert_select "#room-#{id} a[href=?]", new_forum_topic_path(@public)
    assert_select "#room-#{id} a[href=?]", topic_path(@topic, anchor: "reply")
    assert_select "#room-#{id} .personal-desk-title", count: 2
    assert_select "#room-#{id}", text: /Private draft body|Private subject|Private reply body|Other person's draft|Committee|Off duty/, count: 0
    @topic.update!(locked: true)
    @public.update!(access_mode: "staff")
    get root_path
    assert_select "#room-#{id} .personal-desk-title", count: 0
    assert_select "#room-#{id} a[href=?]", drafts_path
    assert Draft.exists?(own.id)
    assert Draft.exists?(reply.id)
  end

  test "draft links disappear when posting permission is revoked while reading remains allowed" do
    group = Group.create!(name: "Workshop", color: "#b14735", badge: "Guide")
    group.memberships.create!(member: @reader)
    forum = @public.category.forums.create!(name: "Restricted bench", access_mode: "groups")
    grant = forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true)
    topic = forum.start_topic(@other, "Bench notes", "An opening")
    make_draft(@reader, forum, "Unpublished topic")
    make_draft(@reader, topic, "Unpublished reply")
    sign_in(@reader)
    get root_path
    id = @plugins.fetch("draft-shelf").id
    assert_select "#room-#{id} .personal-desk-title", count: 0
    grant.update!(can_create_topic: true, can_reply: true)
    get root_path
    assert_select "#room-#{id} a[href=?]", new_forum_topic_path(forum)
    assert_select "#room-#{id} a[href=?]", topic_path(topic, anchor: "reply")
    grant.update!(can_create_topic: false, can_reply: false)
    get root_path
    assert_select "#room-#{id} .personal-desk-title", count: 0
    assert_response :success
    assert_match(/no-store/, response.headers["Cache-Control"])
  end

  test "included package descriptions resolve in both languages" do
    %i[en es-ES].each do |locale|
      I18n.with_locale(locale) do
        SLUGS.each do |slug|
          title, description = I18n.t("extensions.samples.plugins.#{slug}")
          assert title.present?
          assert description.present?
          refute_match(/translation missing/, [title, description].join)
          assert_equal "members", @plugins.fetch(slug).audience
        end
      end
    end
  end

  test "saved searches run directly and never expose inaccessible or another member's searches" do
    global = saved(@reader, "Radio terms")
    scoped = saved(@reader, "Workbench terms", @public)
    saved(@reader, "Committee terms", @private)
    saved(@reader, "Muted terms", @muted)
    saved(@other, "Other person's search")
    ForumMute.create!(member: @reader, forum: @muted)
    sign_in(@reader)
    get root_path
    id = @plugins.fetch("search-book").id
    assert_select "#room-#{id} .personal-desk-title", count: 2
    assert_select "#room-#{id} a[href=?]", saved_search_path(global)
    assert_select "#room-#{id} a[href=?]", saved_search_path(scoped)
    assert_select "#room-#{id}", text: /Committee terms|Muted terms|Other person's search/, count: 0
    get saved_search_path(global)
    assert_response :success
    @public.update!(access_mode: "staff")
    get root_path
    assert_select "#room-#{id} .personal-desk-title", count: 1
  end

  test "reading places use own marks and visible posts, including catch-up positions" do
    ReadMark.create!(member: @reader, topic: @topic, post_id: @reply.id)
    ReadMark.create!(member: @reader, topic: @secret, post_id: @secret.posts.first.id)
    ReadMark.create!(member: @reader, topic: @muted_topic, post_id: @muted_topic.posts.first.id)
    ForumMute.create!(member: @reader, forum: @muted)
    sign_in(@reader)
    get root_path
    id = @plugins.fetch("last-visit").id
    assert_select "#room-#{id} a[href=?]", post_path(@reply)
    assert_select "#room-#{id}", text: /Committee plans|Muted topic/, count: 0
    @reply.update_column(:removed_at, Time.current)
    get root_path
    assert_select "#room-#{id} a[href=?]", post_path(@topic.posts.first)
    assert_select "#room-#{id} .personal-desk-note", text: /catch-up/
  end

  test "collapsed posts are skipped and pinned discussion exceptions remain available" do
    MemberIgnore.create!(member: @reader, ignored: @other)
    TopicFollow.create!(member: @reader, topic: @topic, kind: "subscription")
    ReadMark.create!(member: @reader, topic: @topic, post_id: @reply.id)
    sign_in(@reader)
    get root_path
    watch = @plugins.fetch("watch-desk").id
    places = @plugins.fetch("last-visit").id
    assert_select "#room-#{watch} .personal-desk-title", count: 0
    assert_select "#room-#{places} .personal-desk-title", count: 0
    @topic.update!(pinned: true)
    get root_path
    assert_select "#room-#{places} a[href=?]", post_path(@reply)
    ReadMark.where(member: @reader, topic: @topic).update_all(post_id: @topic.posts.first.id)
    get root_path
    assert_select "#room-#{watch} a[href=?]", post_path(@reply)
  end

  test "a dozen reading places share one query for posts and one for ignored authors" do
    targets = 12.times.map do |index|
      topic = @public.start_topic(@other, "Repair #{index}", "Opening")
      post = topic.posts.first
      ReadMark.create!(member: @reader, topic: topic, post_id: post.id)
      TopicFollow.create!(member: @reader, topic: topic, kind: "subscription")
      [post, topic.posts.create!(member: @other, body: "New reply")]
    end
    desk = PersonalReadingDesk.new(@reader, 12)
    %w[last_visit watch_desk].each_with_index do |component, index|
      assert_queries_match(/SELECT "posts"\."id", "posts"\."topic_id", "posts"\."member_id"/, count: 1) do
        assert_queries_match(/FROM "member_ignores"/, count: 1) do
          entries = ActiveRecord::Base.uncached { desk.rows(component) }
          assert_equal targets.transpose[index].reverse, entries.map(&:target)
        end
      end
    end
  end

  test "an ignored post at either boundary falls back to the next visible reply" do
    prior = @topic.posts.create!(member: @reader, body: "My work")
    last_read = @topic.posts.create!(member: @other, body: "First collapsed post")
    @topic.posts.create!(member: @other, body: "Another collapsed post")
    following = @topic.posts.create!(member: @reader, body: "Next work")
    MemberIgnore.create!(member: @reader, ignored: @other)
    ReadMark.create!(member: @reader, topic: @topic, post_id: last_read.id)
    TopicFollow.create!(member: @reader, topic: @topic, kind: "subscription")
    desk = PersonalReadingDesk.new(@reader, 4)
    assert_equal [prior], desk.rows("last_visit").map(&:target)
    assert_equal [following], desk.rows("watch_desk").map(&:target)
  end

  test "empty panels have useful links and translated text" do
    sign_in(@reader)
    @reader.update!(locale: "es-ES")
    get root_path
    assert_select "#room-#{@plugins.fetch('watch-desk').id} a[href=?]", subscriptions_path
    assert_select "#room-#{@plugins.fetch('draft-shelf').id} a[href=?]", drafts_path
    assert_select "#room-#{@plugins.fetch('search-book').id} a[href=?]", saved_searches_path
    assert_select "#room-#{@plugins.fetch('last-visit').id} a[href=?]", new_posts_path
    assert_select ".personal-desk-empty", text: /No hay publicaciones sin leer/
  end

  private

  def make_draft(member, destination, body, **attrs)
    Draft.create!(member: member, destination: destination, body: body, version: SecureRandom.hex(16),
      submission_key: SecureRandom.uuid, markup: "markdown", **attrs)
  end

  def saved(member, name, forum = nil)
    SavedSearch.create!(member: member, name: name, forum: forum, criteria: JSON.generate(q: "radio"))
  end
end
