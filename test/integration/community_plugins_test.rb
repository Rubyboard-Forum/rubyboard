require "test_helper"

class CommunityPluginsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member(name: "Reader")
    @author = create_member(name: "Writer")
    @ignored = create_member(name: "OtherWriter", email: "other@example.test")
    category = Category.create!(name: "Club")
    @main = category.forums.create!(name: "Clubhouse")
    @side = category.forums.create!(name: "Workbench")
    @private = category.forums.create!(name: "Staff room", access_mode: "staff")
  end

  test "the four samples can be downloaded and installed inactive by an owner" do
    sign_in(@owner)
    %w[poll-booth members-picks photo-strip on-this-day].each do |slug|
      get admin_extensions_path
      assert_response :ok
      path = sample_admin_extensions_path(slug)
      assert_select ".sample-links a[href=?][download]", path
      get path
      assert_response :ok
      assert_equal slug, JSON.parse(response.body).fetch("slug")
      post admin_extensions_path, params: { sample: slug }
      assert_response :redirect
      sample = BoardExtension.find_by!(slug: slug)
      assert_equal 2, sample.manifest.fetch("api")
      assert_not sample.active?
      sample.switch!(true)
    end
    get root_path
    assert_response :ok
    assert_select ".board-widget", count: 4
    assert_select ".community-empty", count: 4
  end

  test "open ballots link to the real poll and reflect voting state and reader access" do
    plugin = enable("poll-booth")
    poll = ballot(@main, "Where should we meet?", days: 7)
    no_deadline = ballot(@main, "Which album next?")
    ballot(@side, "Muted ballot")
    ballot(@private, "Staff-only ballot")
    ballot(@main, "Ignored ballot", author: @ignored)
    ballot(@main, "Expired ballot", days: 1, created_at: 1.day.ago)
    ballot(@main, "Closed ballot", closed_at: Time.current)
    locked = ballot(@main, "Locked ballot")
    locked.topic.update!(locked: true)
    removed = ballot(@main, "Removed ballot")
    removed.topic.posts.first.update_column(:removed_at, Time.current)
    removed.topic.posts.create!(member: @author, body: "A remaining reply")

    get root_path
    assert_response :ok
    assert_select panel(plugin, "li"), count: 4
    assert_select panel(plugin, "a.community-ballot[href=?]"), topic_path(poll.topic_id, anchor: "poll"), text: "View poll"
    assert_select panel(plugin, "time"), count: 1
    assert_select panel(plugin, "strong"), text: no_deadline.question

    sign_in(@reader)
    ForumMute.create!(member: @reader, forum: @side)
    MemberIgnore.create!(member: @reader, ignored: @ignored)
    get root_path
    assert_select panel(plugin, "li"), count: 2
    assert_select panel(plugin, "a.community-ballot[href=?]"), topic_path(poll.topic_id, anchor: "poll"), text: "Vote in poll"
    post poll_votes_path(poll.topic_id), params: { choice: "1" }
    assert_response :see_other
    get root_path
    assert_select panel(plugin, "a.community-ballot"), text: "View your ballot", count: 1
    BoardSetting.current.update!(read_only: true)
    get root_path
    assert_select panel(plugin, "a.community-ballot"), text: "View poll", count: 1
  end

  test "polls below a discussion stay in its real forum and omit the current ballot" do
    plugin = enable("poll-booth", hook: "after_topic", audience: "members")
    opening = ballot(@main, "This topic's poll")
    related = ballot(@main, "Another local poll")
    ballot(@side, "Another forum's poll")
    get topic_path(opening.topic_id)
    assert_select panel(plugin), count: 0

    sign_in(@reader)
    get topic_path(opening.topic_id)
    assert_select panel(plugin, "strong"), count: 1, text: related.question
    get forum_path(@main)
    assert_select panel(plugin), count: 0
  end

  test "members’ picks rank readable posts and use subject or topic title without disclosing voters" do
    plugin = enable("members-picks")
    popular = create_topic(@main, "Restoring an old receiver").posts.first
    popular.update!(subject: "New capacitors and the final test")
    fallback = create_topic(@main, "A plain fallback title").posts.first
    hidden = create_topic(@private, "Off-limits favourite").posts.first
    muted = create_topic(@side, "Muted favourite").posts.first
    ignored = create_topic(@main, "Ignored favourite", author: @ignored).posts.first
    removed = create_topic(@main, "Removed favourite").posts.first
    [popular, hidden, muted, ignored, removed].each do |post|
      thank(post, @reader)
      thank(post, @owner)
    end
    thank(fallback, @reader)
    removed.update_column(:removed_at, Time.current)

    sign_in(@reader)
    ForumMute.create!(member: @reader, forum: @side)
    MemberIgnore.create!(member: @reader, ignored: @ignored)
    assert_no_queries_match(/(?:FROM|JOIN) "post_thanks"/) { get root_path }
    assert_select panel(plugin, ".community-empty"), text: I18n.t("community_plugins.picks.disabled")

    BoardSetting.current.update!(post_thanks_enabled: true)
    get root_path
    assert_response :ok
    assert_select panel(plugin, "li"), count: 2
    assert_equal [popular.subject, fallback.topic.title], css_select(panel(plugin, "li strong")).map(&:text)
    assert_select panel(plugin, "a[href=?]"), post_path(popular), text: popular.subject
    assert_select panel(plugin, "li:first-child .community-count"), text: "2 thanks"
    assert_select panel(plugin, "li:last-child .community-count"), text: "1 thank-you"
    panel_text = css_select(panel(plugin)).first.text
    refute_includes panel_text, @owner.name
    refute_includes panel_text, @reader.name
    get post_path(popular)
    assert_redirected_to topic_path(popular.topic_id, page: 1, anchor: "post-#{popular.id}")
  end

  test "the photo index selects metadata only and respects ignored authors, muted forums and removal" do
    plugin = enable("photo-strip", lines: 2)
    archive = photo(create_topic(@main, "Old photo"), "Older print", created_at: 5.days.ago)
    readable = photo(create_topic(@main, "Recent photo"), "A visible print")
    photo(create_topic(@main, "Overflow photo"), "Another older print", created_at: 6.days.ago)
    photo(create_topic(@main, "Ignored photo", author: @ignored), "Ignored print")
    photo(create_topic(@side, "Muted photo"), "Muted print")
    photo(create_topic(@private, "Private photo"), "Staff print")
    removed = photo(create_topic(@main, "Removed photo"), "Removed print")
    removed.post.update_column(:removed_at, Time.current)

    sign_in(@reader)
    ForumMute.create!(member: @reader, forum: @side)
    MemberIgnore.create!(member: @reader, ignored: @ignored)
    assert_queries_match(/FROM "post_images"/, count: 1) do
      assert_no_queries_match(/SELECT[^;]*(?:"jpeg"|"source_file"|"post_images"\.\*)/i) { get root_path }
    end
    assert_response :ok
    assert_select panel(plugin, "img"), count: 2
    assert_equal [readable.alt_text, archive.alt_text], css_select(panel(plugin, "img")).map { |img| img["alt"] }
    assert_select panel(plugin, "img[src=?][loading=lazy]"), thumbnail_post_image_path(readable.post_id, readable, plugin_id: plugin.id)
    assert_select panel(plugin, "a.community-photo-topic[href=?]"), post_path(readable.post_id), text: readable.post.topic.title

    @reader.update!(show_images: false)
    get root_path
    assert_select panel(plugin, "img"), count: 0
    assert_select panel(plugin, "a[href=?]"), post_image_path(readable.post_id, readable), text: "Photo · #{readable.alt_text}"
  end

  test "topic contact sheets show their own photos even when the forum is muted" do
    plugin = enable("photo-strip", hook: "after_topic")
    topic = create_topic(@main, "Outing photos")
    own_photo = photo(topic, "A print from the outing")
    photo(create_topic(@main, "Another album"), "An unrelated print")
    sign_in(@reader)
    ForumMute.create!(member: @reader, forum: @main)
    get topic_path(topic)
    assert_response :ok
    assert_select panel(plugin, "img"), count: 1
    assert_select panel(plugin, "img[alt=?]"), own_photo.alt_text
  end

  test "thumbnails are smaller and recheck permissions, preferences, audience and activation before cache validation" do
    plugin = enable("photo-strip", audience: "members")
    topic = create_topic(@main, "A seaside walk")
    jpeg = File.open(file_fixture("landscape.png"), "rb") { |file| BoardImage.process!(file) }
    image = photo(topic, "Landscape", jpeg: jpeg)
    url = thumbnail_post_image_path(image.post_id, image, plugin_id: plugin.id)
    get url
    assert_response :not_found

    sign_in(@reader)
    get url
    assert_response :ok
    assert_equal "image/jpeg", response.media_type
    assert_equal [256, 128], BoardImage.jpeg_size(response.body)
    assert_operator response.body.bytesize, :<, jpeg.bytesize
    assert_includes response.headers.fetch("Cache-Control"), "private"
    assert_includes response.headers.fetch("Cache-Control"), "must-revalidate"
    etag = response.headers.fetch("ETag")
    queries = []
    observer = ->(*arguments) { queries << arguments.last[:sql] }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { get url }
    assert_response :ok
    assert_equal 1, queries.count { |sql| sql.include?('FROM "post_images"') }
    assert queries.none? { |sql| sql.include?('"jpeg"') }
    get url, headers: { "If-None-Match" => etag }
    assert_response :not_modified

    @reader.update!(show_images: false)
    get url, headers: { "If-None-Match" => etag }
    assert_response :not_found
    @reader.update!(show_images: true)
    topic.update!(forum: @private)
    get url, headers: { "If-None-Match" => etag }
    assert_response :not_found
    topic.update!(forum: @main)
    ForumMute.create!(member: @reader, forum: @main)
    get url, headers: { "If-None-Match" => etag }
    assert_response :not_found
    ForumMute.where(member: @reader).delete_all
    plugin.switch!(false)
    get url, headers: { "If-None-Match" => etag }
    assert_response :not_found
  end

  test "anniversaries use the reader’s local date and historical offset and respect visibility" do
    travel_to Time.utc(2026, 1, 16, 2, 30) do
      plugin = enable("on-this-day")
      @reader.update!(time_zone: "America/Sao_Paulo", locale: "es-ES")
      correct = create_topic(@main, "January 15 after dark", created_at: Time.utc(2018, 1, 16, 1, 59))
      create_topic(@main, "January 16 at midnight", created_at: Time.utc(2018, 1, 16, 2))
      create_topic(@main, "January 14 after dark", created_at: Time.utc(2018, 1, 15, 1, 59))
      create_topic(@main, "January 15 this year", created_at: Time.utc(2026, 1, 16, 0))
      create_topic(@private, "Secret on January 15", created_at: Time.utc(2023, 1, 16, 0))
      create_topic(@side, "Muted on January 15", created_at: Time.utc(2023, 1, 16, 0))
      create_topic(@main, "Ignored on January 15", author: @ignored, created_at: Time.utc(2023, 1, 16, 0))
      removed = create_topic(@main, "Removed on January 15", created_at: Time.utc(2023, 1, 16, 0))
      removed.posts.first.update_column(:removed_at, Time.current)
      removed.posts.create!(member: @author, body: "A remaining reply")
      ForumMute.create!(member: @reader, forum: @side)
      MemberIgnore.create!(member: @reader, ignored: @ignored)
      sign_in(@reader)
      get root_path
      assert_response :ok
      assert_select panel(plugin, ".community-date"), text: "Temas abiertos el 15 de enero en años anteriores"
      assert_select panel(plugin, "time[datetime='2018-01-15']"), text: "2018"
      assert_select panel(plugin, "li"), count: 1
      assert_select panel(plugin, "a[href=?]"), topic_path(correct), text: correct.title
    end
  end

  test "leap day anniversaries stay in the local forum and use the exact calendar date" do
    travel_to Time.utc(2028, 2, 29, 12) do
      plugin = enable("on-this-day", hook: "forum_header", lines: 1)
      match = create_topic(@main, "Leap-day project", created_at: Time.utc(2024, 2, 29, 12))
      create_topic(@main, "Previous leap-day project", created_at: Time.utc(2020, 2, 29, 12))
      create_topic(@main, "End of ordinary February", created_at: Time.utc(2025, 2, 28, 12))
      create_topic(@side, "Different forum leap-day", created_at: Time.utc(2024, 2, 29, 16))
      get forum_path(@main)
      assert_response :ok
      assert_select panel(plugin, "li"), count: 1
      assert_select panel(plugin, "a[href=?]"), topic_path(match), text: match.title
    end
  end

  private

  def create_topic(forum, title, author: @author, created_at: Time.current)
    forum.start_topic(author, title, "Opening post for #{title}").tap { |topic| topic.update_column(:created_at, created_at) }
  end

  def ballot(forum, question, author: @author, **attributes)
    topic = create_topic(forum, "Discussion · #{question}", author: author)
    Poll.create!(topic: topic, member: author, question: question, options: ["First choice", "Second choice"], **attributes)
  end

  def photo(topic, description, jpeg: "sample bytes", created_at: Time.current)
    entry = topic.posts.first
    PostImage.create!(post: entry, member_id: entry.member_id, jpeg: jpeg, alt_text: description, created_at: created_at)
  end

  def thank(entry, member)
    PostThank.create!(post: entry, member: member, created_at: Time.current)
  end

  def enable(slug, **options)
    plugin = BoardExtension.install!(BoardExtension.sample(slug))
    plugin.configure!(settings: options.stringify_keys, artwork: {}, remove: [], revision: plugin.revision) if options.any?
    plugin.tap { |sample| sample.switch!(true) }
  end

  def panel(plugin, child = nil)
    ["#room-#{plugin.id}", child].compact.join(" ")
  end
end
