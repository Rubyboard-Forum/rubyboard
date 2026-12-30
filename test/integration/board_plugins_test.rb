require "test_helper"

class BoardPluginsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @visitor = create_member
    category = Category.create!(name: "Club")
    @main = category.forums.create!(name: "Clubhouse")
    @other = category.forums.create!(name: "Old equipment")
    @private = category.forums.create!(name: "Leaders", access_mode: "staff")
    @question = @main.start_topic(@visitor, "Anyone around?", "Just arrived")
    @answer = @main.start_topic(@visitor, "Answered", "Where are we meeting?")
    @answer.posts.create!(member: @owner, body: "On the lawn")
    @old = @other.start_topic(@visitor, "On the workbench", "Which screwdriver?")
    @hidden = @private.start_topic(@owner, "Planning", "Staff only")
  end

  test "latest discussions respects visibility, removals and forum mutes while announcements respect their audience" do
    notice = enable_plugin("meetup")
    recent = enable_plugin("recent-topics")
    @question.posts.first.update_column(:removed_at, Time.current)
    get root_path
    assert_select "#room-#{notice.id} .widget-intro", text: notice.options.fetch("text"), count: 1
    assert_select "#room-#{recent.id} li", count: 2
    assert_select "#room-#{recent.id} a", text: @old.title
    assert_select "#room-#{recent.id} a", text: @hidden.title, count: 0
    assert_select "#room-#{recent.id} a", text: @question.title, count: 0
    ForumMute.create!(forum: @other, member: @visitor)
    sign_in(@visitor)
    get root_path
    assert_select "#room-#{notice.id}", count: 0
    assert_select "#room-#{recent.id} li", count: 1
    assert_select "#room-#{recent.id} a", text: @answer.title
    delete session_path
    sign_in(@owner)
    get root_path
    assert_select "#room-#{recent.id} a", text: @hidden.title
  end

  test "discussion hooks follow their own forum and leave out closed or answered questions" do
    plugin = enable_plugin("unanswered")
    locked = @main.start_topic(@visitor, "Closed question", "Time?")
    locked.update!(locked: true)
    get forum_path(@main)
    assert_select ".board-widget", count: 0
    sign_in(@visitor)
    get forum_path(@main)
    assert_select ".board-widget li", count: 1
    assert_select ".board-widget a", text: @question.title
    get forum_path(@other)
    assert_select ".board-widget a", text: @old.title
    plugin.configure!(settings: { "hook" => "after_topic" }, artwork: {}, remove: [], revision: plugin.revision)
    get forum_path(@main)
    assert_select ".board-widget", count: 0
    get topic_path(@question)
    assert_select ".board-widget li", count: 0
    assert_select ".board-widget .pad", text: I18n.t("extensions.no_questions")
    get topic_path(@answer)
    assert_select ".board-widget li", count: 1
    assert_select ".board-widget a", text: @question.title
  end

  test "editing a legacy room upgrades the API without exposing chat to guests" do
    room = enable_plugin("live-chat")
    sign_in(@owner)
    get edit_admin_extension_path(room)
    assert_select "select#extension_settings_audience option", count: 1, text: "Signed-in members"
    patch configure_admin_extension_path(room), params: {
      revision: room.revision, extension_settings: { audience: "everyone", lines: "20" }
    }
    assert_response :unprocessable_content
    assert_equal 1, room.reload.manifest["api"]
    patch configure_admin_extension_path(room), params: {
      revision: room.revision, extension_settings: { hook: "before_forums", lines: "8", heading: "Our room" }
    }
    assert_redirected_to edit_admin_extension_path(room)
    assert_equal 2, room.reload.manifest["api"]
    assert_equal 8, room.options["lines"]
    assert_equal "members", room.audience
    get root_path
    assert_select ".board-widget h2", text: "Our room"
    delete session_path
    get root_path
    assert_select ".board-widget", count: 0
  end

  test "panels start open, respect the room audience and identify changed settings" do
    recent = enable_plugin("recent-topics")
    chat = enable_plugin("live-chat")
    get root_path
    assert_select "details.category-panel[open][data-fold] > summary.bar", count: 1
    assert_select "details#room-#{recent.id}[open][data-fold=?] > summary h2", recent.revision,
      text: recent.options.fetch("heading")
    assert_select "#room-#{chat.id}", count: 0
    assert_select "script[src*='board_panels'][defer]", count: 1
    assert_select "script[src*='/chat-']", count: 0

    initial = recent.revision
    recent.configure!(settings: { "heading" => "Just in" }, artwork: {}, remove: [], revision: initial)
    refute_equal initial, recent.revision
    sign_in(@visitor)
    get root_path
    assert_select "details#room-#{recent.id}[data-fold=?] > summary h2", recent.revision, text: "Just in"
    assert_select "details#room-#{chat.id}[open] [data-room]", count: 1
    assert_select "script[src*='/chat-'][defer]", count: 1
  end

  test "a missing server component cannot take down the board or be activated" do
    widget = enable_plugin("recent-topics")
    data = widget.manifest.deep_dup
    data["options"]["component"] = "retired"
    widget.update_column(:manifest, data)
    get root_path
    assert_response :success
    assert_select ".board-widget", count: 0
    sign_in(@owner)
    get admin_extensions_path
    assert_select ".extension-row p", text: I18n.t("extensions.missing_component")
    patch admin_extension_path(widget), params: { active: "0" }
    assert_redirected_to admin_extensions_path
    patch admin_extension_path(widget), params: { active: "1" }
    assert_response :unprocessable_content
    assert_not widget.reload.active?
  end

  private

  def enable_plugin(slug)
    BoardExtension.install!(BoardExtension.sample(slug)).tap { |package| package.switch!(true) }
  end
end
