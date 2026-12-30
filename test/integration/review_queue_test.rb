require "test_helper"

class ReviewQueueTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner", time_zone: "America/Los_Angeles")
    @moderator = create_member(name: "Referee")
    @forum = Category.create!(name: "Club").forums.create!(name: "Public", access_mode: "public")
    @private = @forum.category.forums.create!(name: "Private", access_mode: "staff")
    group = Group.create!(name: "Reviewers")
    group.members << @moderator
    @grant = @forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, can_moderate: true)
  end

  test "filters and counts share the moderator's current review scope" do
    hold("First", signal: nil)
    hold("Flagged")
    hold("Hidden", forum: @private)
    hold("Own", author: @moderator)
    sign_in @moderator
    get post_reviews_path(filter: "flagged")
    assert_response :success
    assert_select ".feed-links a[href=?]", post_reviews_path, text: "All (2)"
    assert_select ".feed-links a[aria-current=page]", "Flagged (1)"
    assert_select ".feed-links a[href=?]", post_reviews_path(filter: "first"), text: "Unflagged first posts (1)"
    assert_select ".review-heading", count: 1, text: /Flagged/
    assert_no_match(/Private note from (First|Hidden|Own)/, response.body)
    get post_reviews_path(filter: "first")
    assert_select ".review-heading", count: 1, text: /First/
    assert_select ".feed-links a[aria-current=page]", "Unflagged first posts (1)"
    get post_reviews_path(filter: "unknown")
    assert_select ".feed-links a[aria-current=page]", "All (2)"
    assert_select ".review-heading", count: 2
    get admin_spam_settings_path
    assert_response :forbidden
    @grant.destroy!
    get post_reviews_path(filter: "flagged")
    assert_response :forbidden
  end

  test "individual reviews and bulk confirmation keep the filter and page through errors and decisions" do
    hold("Routine", signal: nil)
    ReviewBatch::MAX.times { |i| hold("Writer#{i}") }
    one, two = hold("Last"), hold("Later")
    sign_in @moderator
    context = { filter: "flagged", page: 2 }
    path = post_reviews_path(context)
    get post_reviews_path(filter: "flagged")
    assert_select ".pages a[rel=next][href=?]", path
    assert_select ".page-jump input[name=filter][value=flagged]"
    get path
    assert_select ".review-heading", count: 2
    assert_select "form[action=?]", post_review_path(one, context)
    assert_select "#batch-review[action=?]", selection_post_reviews_path(context)
    patch post_review_path(one, context), params: { decision: "declined", reason: "" }
    assert_redirected_to path
    assert_nil one.reload.decision
    patch post_review_path(one, context), params: { decision: "declined", reason: "Off topic" }
    assert_redirected_to path
    assert_equal "declined", one.reload.decision

    post selection_post_reviews_path(context), params: { ids: [one.id], decision: "approved" }
    assert_redirected_to path
    post selection_post_reviews_path(context), params: { ids: [two.id], decision: "approved" }
    assert_response :success
    assert_select "a[href=?]", path, count: 2
    assert_select "form[action=?]", decide_post_reviews_path(context)
    token = css_select("input[name=token]").first["value"]
    post decide_post_reviews_path(context), params: { token: token, reason: "" }
    assert_redirected_to path
    assert_nil two.reload.decision
    post decide_post_reviews_path(context), params: { token: token, reason: "Useful post" }
    assert_redirected_to path
    assert_equal "approved", two.reload.decision
    follow_redirect!
    assert_select ".feed-links a[aria-current=page]", "Flagged (25)"
    assert_select ".review-heading", count: 25
    assert_select "#batch-review[action=?]", selection_post_reviews_path(filter: "flagged")
    assert_no_match(/Private note from Routine/, response.body)
    post decide_post_reviews_path(context), params: { token: token, reason: "Replay" }
    assert_redirected_to path
    assert_match(/expired/, flash[:alert])
  end

  test "owner outcomes use UTC submission dates and the same scope as the live queue link" do
    travel_to Time.utc(2027, 4, 10, 0, 15) do
      start = Time.now.utc.beginning_of_day - (SpamActivity::WINDOW - 1).days
      hold("Approved").decide!(@moderator, "approved", "Private reason")
      hold("Declined").decide!(@moderator, "declined", "Private reason")
      hold("Withdrawn").tap { |item| item.withdraw!(item.member) }
      hold("Boundary").update_column(:created_at, start)
      hold("Older", signal: "links").update_column(:created_at, start - 1.second)
      hold("First", signal: nil)
      hold("Another", signal: "phrase", forum: @private)
      hold("Own", author: @owner, signal: "repeat")
      sign_in @owner
      statements = []
      subscriber = lambda do |*args|
        sql = args.last[:sql]
        statements << sql if sql.match?(/SELECT .* FROM "post_reviews"/i)
      end
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") { get admin_spam_settings_path }
      assert_response :success
      assert statements.any? { |sql| sql.include?("GROUP BY") && sql.include?("decision") }
      assert_no_match(/"post_reviews"\.(\*|"payload"|"reason")/, statements.join)
      assert_select "#flagged-reviews .row", count: 2
      assert_select "#flagged-reviews .row:first-of-type" do
        assert_select "strong", "Matched a domain rule"
        assert_select "p", "Pending 1 · Approved 1 · Declined 1 · Withdrawn 1"
      end
      assert_select "#flagged-reviews .row:last-of-type" do
        assert_select "strong", "Matched a phrase rule"
        assert_select "p", "Pending 1 · Approved 0 · Declined 0 · Withdrawn 0"
      end
      assert_no_match(/Private note|Private reason|Boundary|Another|translation_missing/, response.body)
      assert_select "a[href=?]", post_reviews_path(filter: "flagged"), text: "3 flagged posts waiting for review"
      get post_reviews_path(filter: "flagged")
      assert_select ".review-heading", count: 3
      assert_includes response.body, "Private note from Older"
      refute_includes response.body, "Private note from Own"
    end
  end

  test "Spanish owners see empty and populated results and return to the same filtered queue after declining" do
    @owner.update!(locale: "es-ES")
    sign_in @owner
    get admin_spam_settings_path
    assert_select "#flagged-reviews p", /No se marcó ningún mensaje/
    entry = hold("Ana")
    get admin_spam_settings_path
    assert_select "#flagged-reviews h2", "Mensajes marcados · últimos 30 días (UTC)"
    assert_select "#flagged-reviews .row p", "Pendientes 1 · Aprobados 0 · Rechazados 0 · Retirados 0"
    path = post_reviews_path(filter: "flagged")
    get path
    assert_select ".feed-links a[aria-current=page]", "Marcados (1)"
    post selection_post_reviews_path(filter: "flagged"), params: { ids: [entry.id], decision: "declined" }
    assert_select "a[href=?]", path, text: "Cancelar"
    token = css_select("input[name=token]").first["value"]
    post decide_post_reviews_path(filter: "flagged"), params: { token: token, reason: "Fuera de tema" }
    assert_redirected_to path
    follow_redirect!
    assert_select ".pad", "No hay mensajes marcados pendientes de revisión."
    get admin_spam_settings_path
    assert_select "#flagged-reviews .row p", "Pendientes 0 · Aprobados 0 · Rechazados 1 · Retirados 0"
    refute_includes response.body, "Fuera de tema"
  end

  private

  def hold(name, signal: "domain", forum: @forum, author: create_member(name: name))
    fields = { body_title: "Topic #{name}", body: "Private note from #{name}", submission_key: SecureRandom.uuid }
    PostReview.hold!(author, forum, Composition.new(author, forum, fields), spam_signal: signal)
  end
end
