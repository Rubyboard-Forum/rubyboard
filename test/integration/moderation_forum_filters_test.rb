require "test_helper"

class ModerationForumFiltersTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @moderator = create_member(name: "Steward")
    @peer = create_member(name: "Guide")
    @author = create_member(name: "Writer")
    @reporter = create_member(name: "Reporter")
    category = Category.create!(name: "Club")
    @forum = category.forums.create!(name: "Workshop", access_mode: "public")
    @other = category.forums.create!(name: "Garden", access_mode: "public")
    @hidden = category.forums.create!(name: "Secret archive", access_mode: "staff")
    @grant = moderates(@forum)
    @other_grant = moderates(@other)
  end

  test "pending forum and signal constrain counts age selection confirmation and decisions" do
    older = hold(@forum, "phrase", time: 3.days.ago)
    one = hold(@forum, "domain", time: 2.days.ago)
    first = hold(@forum, nil)
    elsewhere = hold(@other, "domain", time: 4.days.ago)
    hidden = hold(@hidden, "domain", time: 10.days.ago)
    sign_in(@moderator)
    context = { forum_id: @forum.id, filter: "flagged", signal: "domain" }
    path = post_reviews_path(context)
    get path
    assert_response :success
    assert_select ".queue-filters select[name=forum_id] option", count: 3
    assert_select ".queue-filters select[name=forum_id] option[selected][value=?]", @forum.id.to_s
    assert_select ".queue-filters select[name=signal] option[selected][value=domain]"
    assert_select ".queue-summary strong", "1 pending post"
    assert_equal one.created_at.to_i, Time.iso8601(css_select(".queue-summary time").first["datetime"]).to_i
    assert_select ".feed-links a[href=?]", post_reviews_path(forum_id: @forum.id), text: "All (3)"
    assert_select ".feed-links a[aria-current=page]", "Flagged (2)"
    assert_select ".feed-links a[href=?]", post_reviews_path(forum_id: @forum.id, filter: "first"), text: "Unflagged first posts (1)"
    assert_equal [one.id], pending_ids
    refute_includes response.body, @hidden.name

    [older, first, elsewhere, hidden].each do |review|
      post selection_post_reviews_path(context), params: { ids: [one.id, review.id], decision: "declined" }
      assert_redirected_to path
      patch post_review_path(review, context), params: { decision: "declined", reason: "Review" }
      assert_response :not_found
    end
    token = preview(one, context)
    [{}, context.except(:forum_id), context.except(:signal), context.merge(signal: "phrase")].each do |altered|
      post decide_post_reviews_path(altered), params: { token: token, reason: "Review" }
      assert_redirected_to post_reviews_path(altered)
      assert_nil one.reload.decision
    end
    post decide_post_reviews_path(context), params: { token: token, reason: "Review" }
    assert_redirected_to path
    assert_equal "declined", one.reload.decision
    assert_equal [older.id, first.id, elsewhere.id, hidden.id].sort, PostReview.pending.ids.sort
    follow_redirect!
    assert_select ".queue-summary strong", "0 pending posts"
    assert_select ".queue-summary time", count: 0
  end

  test "out of scope malformed and revoked filters never widen the pending queue" do
    one = hold(@forum, "phrase")
    elsewhere = hold(@other, "domain")
    hold(@hidden, "links")
    sign_in(@moderator)
    context = { forum_id: @forum.id, signal: "phrase", filter: "flagged" }
    token = preview(one, context)
    @grant.destroy!
    [context, { forum_id: @hidden.id }, { forum_id: "bad" }, { forum_id: ["1"] },
      { signal: "bad" }, { filter: "first", signal: "phrase" }].each do |filter|
      get post_reviews_path(filter)
      assert_response :success
      assert_select ".review-heading", count: 0
      assert_includes response.body, "This filter is no longer available."
      refute_includes response.body, @hidden.name
    end
    post decide_post_reviews_path(context), params: { token: token, reason: "Review" }
    assert_redirected_to post_reviews_path(context)
    assert_nil one.reload.decision
    patch post_review_path(elsewhere, context), params: { decision: "declined", reason: "Review" }
    assert_response :not_found
    get post_reviews_path
    assert_equal [elsewhere.id], pending_ids
    assert_select ".queue-filters", count: 0
  end

  test "owner sees all-age waiting signal links independent of recent outcomes in Spanish" do
    hold(@forum, "phrase", time: 60.days.ago)
    hold(@other, "links")
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get admin_spam_settings_path
    assert_response :success
    assert_select "#flagged-reviews .row", count: 1
    assert_select "#flagged-reviews .queue-signal-links a[href=?]", post_reviews_path(filter: "flagged", signal: "phrase"), count: 1
    assert_select "#flagged-reviews .queue-signal-links a[href=?]", post_reviews_path(filter: "flagged", signal: "links"), count: 1
    assert_includes response.body, "Pendientes ahora (todas las fechas)"
    get post_reviews_path(filter: "flagged", signal: "phrase")
    assert_select ".queue-summary strong", "1 mensaje pendiente"
    assert_select ".queue-filters label[for=forum_id]", "Foro"
    assert_select ".queue-filters label[for=signal]", "Motivo de revisión"
    assert_select ".translation_missing", count: 0
  end

  test "report queues and case actions keep original forum scope and waiting dates" do
    first = report(@forum, time: 4.days.ago)
    second = report(@other, time: 5.days.ago)
    private_report = report(@hidden, time: 20.days.ago)
    busy = report(@forum, time: 6.days.ago)
    busy.claim!(@peer)
    closed = report(@forum)
    closed.claim!(@peer)
    closed.resolve!(@peer, disposition: "dismissed", reason: "Reviewed")
    appeal = report(@forum)
    appeal.claim!(@peer)
    appeal.resolve!(@peer, disposition: "warning", reason: "Reviewed")
    appeal.appeal_warning!(@author, "Please review")
    sign_in(@moderator)
    context = { queue: "available", sort: "oldest", forum_id: @forum.id }
    get moderation_center_path
    assert_select ".queue-forum-links a[href=?]", post_reviews_path(forum_id: @forum.id)
    assert_select ".queue-forum-links a[href=?]", moderation_reports_path(queue: "available", forum_id: @forum.id)
    get moderation_reports_path(context)
    assert_equal [first.id], report_ids
    assert_equal first.created_at.to_i, Time.iso8601(css_select(".panel > .pad time").first["datetime"]).to_i
    assert_select ".queue-filters select option", count: 3
    refute_includes response.body, @hidden.name
    get moderation_reports_path(forum_id: @forum.id, sort: "oldest")
    assert_equal [busy.id, first.id], report_ids
    get moderation_reports_path(queue: "closed", forum_id: @forum.id)
    assert_equal [closed.id], report_ids
    %w[appeals actionable].each do |queue|
      get moderation_reports_path(queue: queue, forum_id: @forum.id)
      assert_equal [appeal.id], report_ids
      assert_equal appeal.appeal.created_at.to_i, Time.iso8601(css_select(".panel > .pad time").first["datetime"]).to_i
    end

    target = moderation_report_path(first, **context)
    get target
    assert_select "a[href=?]", moderation_reports_path(context), text: "Moderation queue"
    patch claim_moderation_report_path(first, **context)
    assert_redirected_to target
    post note_moderation_report_path(first, **context), params: { staff_note: "Reviewed" }
    assert_redirected_to target
    get new_post_removal_path(first.post_id, report_id: first.id, **context)
    assert_response :success
    assert_select "a[href=?]", target
    get new_post_removal_path(second.post_id, report_id: second.id, **context)
    assert_response :not_found
    patch claim_moderation_report_path(second, **context)
    assert_response :not_found
    assert_nil second.reload.assignee
    patch release_moderation_report_path(first, **context)
    assert_redirected_to target
    assert_nil first.reload.assignee

    @grant.destroy!
    get moderation_reports_path(context)
    assert_response :success
    assert_empty report_ids
    assert_includes response.body, "This filter is no longer available."
    get moderation_reports_path(forum_id: @hidden.id, queue: "appeals")
    assert_empty report_ids
    refute_includes response.body, @hidden.name
    patch claim_moderation_report_path(first, **context)
    assert_response :not_found
    patch claim_moderation_report_path(second, **context)
    assert_response :not_found
    get moderation_reports_path
    assert_equal [second.id], report_ids
    assert_select ".queue-filters", count: 0
    assert_nil private_report.reload.assignee
  end

  test "pagination and Spanish report labels retain the selected forum" do
    26.times { |i| report(@forum, time: 1.day.ago + i.seconds) }
    report(@other)
    26.times { |i| hold(@forum, "domain") }
    @moderator.update!(locale: "es-ES")
    sign_in(@moderator)
    context = { forum_id: @forum.id, queue: "available", sort: "oldest" }
    get moderation_reports_path(context)
    assert_select ".queue-filters label[for=forum_id]", "Foro"
    assert_select ".pages a[href=?]", moderation_reports_path(context.merge(page: 2))
    get moderation_reports_path(context.merge(page: 2))
    assert_equal 1, report_ids.size
    assert_select ".panel .row a[href=?]", moderation_report_path(report_ids.first, **context.merge(page: 2))
    context = { forum_id: @forum.id, filter: "flagged", signal: "domain" }
    get post_reviews_path(context)
    assert_select ".pages a[rel=next][href=?]", post_reviews_path(context.merge(page: 2))
    get post_reviews_path(context.merge(page: 2))
    assert_equal 1, pending_ids.size
    assert_select "#batch-review[action=?]", selection_post_reviews_path(context.merge(page: 2))
    assert_select ".translation_missing", count: 0
  end

  test "report number lookup works across queue states within the moderated forum selection" do
    closed = report(@forum)
    closed.claim!(@peer)
    closed.resolve!(@peer, disposition: "dismissed", reason: "Reviewed")
    other = report(@other)
    hidden = report(@hidden)
    conflict = report(@forum)
    conflict.update!(reporter: @moderator)
    @moderator.update!(locale: "es-ES")
    sign_in(@moderator)

    context = { forum_id: @forum.id, queue: "available", sort: "oldest" }
    get moderation_reports_path(context)
    assert_select "form[role=search] label[for=report_number]", "Número de denuncia"
    assert_select "form[role=search] input[name=forum_id][value=?]", @forum.id.to_s
    get moderation_reports_path(context.merge(report_number: " ##{closed.id} "))
    assert_redirected_to moderation_report_path(closed, **context)
    follow_redirect!
    assert_select "a[href=?]", moderation_reports_path(context)

    [other.id, hidden.id, conflict.id, "9223372036854775808", ["1"], "invalid"].each do |number|
      get moderation_reports_path(context.merge(report_number: number))
      assert_response :success
      assert_select "[role=alert]", "No hay ninguna denuncia con ese número disponible en los foros seleccionados."
      assert_select ".report-line a[href*=?]", "/moderation/reports/#{hidden.id}", count: 0
      refute_includes response.body, @hidden.name
    end
    get moderation_reports_path(report_number: other.id)
    assert_redirected_to moderation_report_path(other)
  end

  test "the center links straight to flagged posts within a moderator's scope" do
    flagged = hold(@forum, "links")
    hold(@other, nil)
    hold(@hidden, "links")
    @moderator.update!(locale: "es-ES")
    sign_in(@moderator)
    get moderation_center_path
    assert_select ".mod-tool a[href=?]", post_reviews_path(filter: "flagged"), text: "1 mensaje marcado pendiente de revisión"
    get post_reviews_path(filter: "flagged")
    assert_equal [flagged.id], pending_ids
    assert_select "a[href=?]", admin_board_settings_path(anchor: "posting-controls"), count: 0
  end

  private

  def moderates(forum)
    group = Group.create!(name: "#{forum.name} stewards")
    group.members << [@moderator, @peer]
    forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, can_moderate: true)
  end

  def hold(forum, signal, time: Time.current)
    @pending_number = @pending_number.to_i + 1
    member = create_member(name: "Pending#{@pending_number}")
    composition = Composition.new(member, forum, { body_title: "Pending topic", body: "Waiting for review", submission_key: SecureRandom.uuid })
    PostReview.hold!(member, forum, composition, spam_signal: signal).tap { |review| review.update_columns(created_at: time) }
  end

  def report(forum, time: Time.current)
    topic = forum.start_topic(@author, "Topic for reports", "Post for review")
    Report.create!(post_id: topic.posts.sole.id, author: @author, reporter: @reporter, forum: forum, category: "spam", created_at: time)
  end

  def preview(review, context)
    post selection_post_reviews_path(context), params: { ids: [review.id], decision: "declined" }
    assert_response :success
    css_select("input[name=token]").first["value"]
  end

  def pending_ids
    css_select(".review-heading input[form=batch-review]").map { |input| input["value"].to_i }
  end

  def report_ids
    css_select(".panel .row a").map { |link| URI.parse(link["href"]).path.split("/").last.to_i }
  end
end
