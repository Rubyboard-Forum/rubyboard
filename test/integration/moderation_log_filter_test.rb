require "test_helper"

class ModerationLogFilterTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @moderator = create_member(name: "Steward")
    @writer = create_member(name: "Writer")
    @reporter = create_member(name: "Witness")
    @category = Category.create!(name: "Community")
    @forum = @category.forums.create!(name: "Photo hall", access_mode: "public")
    @related = @category.forums.create!(name: "Workshop", access_mode: "public")
    @private_forum = @category.forums.create!(name: "Private committee", access_mode: "staff")
    @group = Group.create!(name: "Stewards")
    @group.members << @moderator
    @grant = grant(@forum)
    @related_grant = grant(@related)
    @topic = @forum.start_topic(@writer, "Film photography", "Opening")
    @entry = @topic.posts.create!(member: @writer, body: "Old post under review")
  end

  test "an old matching removal is found across pages and restoration returns to the same filters" do
    hidden = hide(@entry, "Old removal decision")
    35.times { |index| event(:hide_post, @entry, forum: @forum, reason: "Later removal #{index}") }
    70.times { |index| event(:change_topic, @topic, forum: @forum, reason: "Unrelated action #{index}") }
    sign_in(@moderator)
    filters = { actor: "hos", forum_id: @forum.id, event_action: "hide_post", target_type: "Post", target_id: @entry.id }
    get moderation_log_path(**filters)
    assert_response :ok
    assert_select "details[open] summary", "Filter actions"
    assert_select "input[name=actor][value=hos]"
    assert_select "select[name=forum_id] option[selected][value=?]", @forum.id.to_s
    assert_select ".moderation-log .row", 30
    assert_select "a[rel=next][href=?]", moderation_log_path(**filters, page: 2)
    get moderation_log_path(**filters, page: 2)
    assert_response :ok
    assert_select ".moderation-log .row", 6
    assert_includes response.body, "Old removal decision"
    refute_includes response.body, "Unrelated action"
    assert_select "a[rel=prev][href=?]", moderation_log_path(**filters)
    context = log_context(filters, page: 2)
    back = moderation_log_path(**filters, page: 2)
    review = edit_post_removal_path(@entry, **context)
    assert_select "#moderation_event_#{hidden.removal_event_id} a[href=?]", review
    get review
    assert_response :ok
    assert_select "a[href=?]", back, text: "Cancel"
    action = css_select(".removal-review form").sole["action"]
    revision = css_select("input[name=revision]").sole["value"]
    patch action, params: { revision: revision, reason: "" }
    assert_response :unprocessable_content
    assert_select "a[href=?]", back, text: "Cancel"
    patch action, params: { revision: revision, reason: "Resolved" }
    assert_redirected_to back
    follow_redirect!
    assert_response :ok
    assert Post.exists?(@entry.id)
    assert_select "a[href=?]", review, count: 0
  end

  test "search preserves hidden toggle and only links reviewable reports in the original forum" do
    report = Report.submit!(@reporter, @entry.id, category: "spam", details: "Old case", revision: @entry.revision_number)
    own = Report.submit!(@moderator, @entry.id, category: "spam", details: "Own case", revision: @entry.revision_number)
    hide(@entry, "Hidden content")
    sign_in(@moderator)
    filters = { filter: "hidden", target_type: "Post", target_id: @entry.id }
    get moderation_log_path(**filters.merge(target_id: "##{@entry.id}"))
    assert_response :ok
    assert_select ".moderation-log .row", 1
    assert_select "input[name=filter][value=hidden]"
    assert_select "a[href=?]", moderation_log_path(**filters.except(:filter)), text: "All actions"
    context = log_context(filters)
    report_path = moderation_report_path(report, **context)
    assert_select "a[href=?]", report_path
    assert_select "a[href=?]", moderation_report_path(own, **context), count: 0
    get report_path
    assert_response :ok
    back = moderation_log_path(**filters)
    assert_select "a[href=?]", back, text: "Return to moderation log"
    patch claim_moderation_report_path(report, **context)
    assert_redirected_to report_path
    follow_redirect!
    assert_select "a[href=?]", back, text: "Return to moderation log"
    review = edit_post_removal_path(@entry, report_id: report.id, **context)
    assert_select "a[href=?]", review
    get review
    patch post_removal_path(@entry, report_id: report.id, **context), params: { revision: css_select("input[name=revision]").sole["value"], reason: "Reviewed" }
    assert_redirected_to report_path
    follow_redirect!
    assert_select "a[href=?]", back
    get back
    assert_select ".moderation-log .row", 0
  end

  test "a filtered cleanup receipt keeps the path back through a post restore" do
    chosen = SpamCleanup.select(@moderator, [@entry.id.to_s], SpamCleanup.list_token(@moderator, [@entry]))
    batch = SpamCleanup.commit!(@moderator, chosen.token, "Bulk spam")
    sign_in(@moderator)
    filters = { actor: "Steward", event_action: "hide_post", forum_id: @forum.id, target_type: "Post", target_id: @entry.id }
    get moderation_log_path(**filters)
    context = log_context(filters)
    receipt_path = spam_cleanup_batch_path(batch, **context)
    assert_select "a[href=?]", receipt_path
    get receipt_path
    back = moderation_log_path(**filters)
    assert_select "a[href=?]", back, text: "Return to moderation log"
    review = edit_post_removal_path(@entry, receipt_id: batch.id, **context)
    assert_select "a[href=?]", review
    get review
    assert_select "a[href=?]", receipt_path, text: "Cancel"
    patch post_removal_path(@entry, receipt_id: batch.id, **context), params: { revision: css_select("input[name=revision]").sole["value"], reason: "False positive" }
    assert_redirected_to receipt_path
    follow_redirect!
    assert_select "a[href=?]", back, text: "Return to moderation log"
    assert Post.exists?(@entry.id)
  end

  test "forum and other filters narrow visible actions without disclosing denied names or reasons" do
    event(:move_topic, @topic, forum: @forum, related: @related, reason: "Moved within assigned boards")
    secret_topic = @private_forum.start_topic(@owner, "Closed meeting", "Secret text")
    event(:change_topic, secret_topic, forum: @private_forum, reason: "Private decision")
    sign_in(@moderator)
    get moderation_log_path(forum_id: @related.id)
    assert_response :ok
    assert_select ".moderation-log .row", 1
    assert_includes response.body, "Moved within assigned boards"
    refute_includes response.body, "Private decision"
    refute_includes response.body, @private_forum.name
    assert_select "select[name=forum_id] option[value=?]", @private_forum.id.to_s, count: 0
    get moderation_log_path(forum_id: @private_forum.id)
    assert_response :ok
    assert_select ".moderation-log .row", 0
    assert_select "[role=alert]", "One or more filters are invalid or unavailable. Check your choices."
    refute_includes response.body, @private_forum.name
    refute_includes response.body, "Private decision"
    get moderation_log_path(target_id: "invalid", actor: ["Host"])
    assert_response :ok
    assert_select ".moderation-log .row", 0
    @related_grant.destroy!
    get moderation_log_path(forum_id: @forum.id)
    assert_response :ok
    assert_select ".moderation-log .row", 0
    refute_includes response.body, "Moved within assigned boards"
    @grant.destroy!
    get moderation_log_path(forum_id: @forum.id)
    assert_response :forbidden
  end

  test "Spanish moderation filters render and retain the selected criteria" do
    @moderator.update!(locale: "es-ES")
    sign_in(@moderator)
    get moderation_log_path(actor: "Steward", target_type: "Topic")
    assert_response :ok
    assert_select "summary", "Filtrar acciones"
    assert_select "label[for=actor]", "Nombre del moderador"
    assert_select "button[type=submit]", "Filtrar"
    assert_select "input[name=actor][value=Steward]"
    assert_select ".moderation-log p", "Ninguna acción de moderación coincide con estos filtros."
  end

  private

  def grant(forum)
    forum.forum_grants.create!(audience: "group", group: @group, can_view: true, can_read: true, can_moderate: true)
  end

  def hide(post, reason)
    PostRemoval.change!(post, actor: @owner, revision: PostRemoval.revision(post), restore: false, reason: reason)
  end

  def event(action, target, forum:, reason:, related: nil)
    ModerationEvent.record!(actor: @owner, action: action, target: target, forum: forum, related_forum: related, reason: reason)
  end

  def log_context(filters, page: nil)
    filters.merge(page: page).compact.transform_keys { |key| "log_#{key}".to_sym }.merge(log_return: "1")
  end
end
