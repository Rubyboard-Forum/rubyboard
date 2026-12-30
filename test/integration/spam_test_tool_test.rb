require "test_helper"

class SpamTestToolTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Writer")
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
  end

  test "only an owner can inspect rules or run a check" do
    SpamSetting.current.update!(phrases: "forbidden")
    get admin_spam_test_path
    assert_redirected_to new_session_path
    check("forbidden")
    assert_redirected_to new_session_path
    team = Group.create!(name: "Staff")
    team.members << @writer
    @forum.forum_grants.create!(audience: "group", group: team, can_view: true, can_read: true, can_moderate: true)
    sign_in @writer
    get admin_spam_test_path
    assert_response :forbidden
    check("forbidden")
    assert_response :forbidden
    assert_select "#test-result", count: 0
    delete session_path
    sign_in @owner
    get admin_spam_settings_path
    assert_select "a[href=?]", admin_spam_test_path
    get admin_spam_test_path
    assert_response :success
    assert_select "form[action=?][method=post][autocomplete=off]", admin_spam_test_path
    assert_select "#test-result", count: 0
  end

  test "all matching saved rules and the same primary signal as actual publication" do
    SpamSetting.current.update!(domains: "example.test\nsub.example.test", phrases: "buy now\n++ tools", new_member_links: 1)
    first = word("C++")
    second = word("Música")
    disabled = word("today", enabled: false)
    sign_in @owner
    title = "Buy   now today"
    body = "C++ tools and MU\u0301SICA https://SUB.EXAMPLE.test/índice and https://other.test"
    assert_no_difference %w[Post.count Topic.count PostReview.count SpamActivity.count SpamRule::Edit.count
      Alert.count Submission.count Draft.count] do
      check(body, title: title, author: "first")
      assert_response :success
      assert_select "#test-result h2", "Flagged for review"
      assert_select "#test-result strong", "Queue reason · Matched a domain rule"
      assert_select "#test-result dd", "example.test · sub.example.test"
      assert_select "#test-result dd", "buy now · ++ tools"
      assert_select "#test-result dd a[href=?]", admin_spam_rule_path(first), text: "C++"
      assert_select "#test-result dd a[href=?]", admin_spam_rule_path(second), text: "Música"
      assert_select "#test-result dd a[href=?]", admin_spam_rule_path(disabled), count: 0
      assert_select "#test-result", /2 found, 1 allowed/
      assert_select "option[value=first][selected]"
      refute_includes response.body, "original-replacement"
    end
    delete session_path
    sign_in @writer
    post forum_topics_path(@forum), params: { body_title: title, body: body, submission_key: SecureRandom.uuid }
    assert_redirected_to my_submissions_path
    assert_equal "domain", PostReview.sole.spam_signal
  end

  test "the title counts for newcomer checks but the board links cap checks the body only" do
    SpamSetting.current.update!(new_member_links: 1)
    BoardSetting.current.update!(links_per_post: 1)
    sign_in @owner
    body = "See https://one.test"
    title = "See https://two.test"
    check(body, title: title)
    assert_select "#test-result h2", "No hold under the checks tested"
    check(body, title: title, author: "recent")
    assert_select "#test-result h2", "Flagged for review"
    assert_select "#test-result strong", "Queue reason · New member link limit"
    assert_select "#test-result dd", "1 found, 1 allowed"
    assert_select "#test-result dd", /2 found, 1 allowed/
    check("#{body} #{title}", author: "recent")
    assert_select "#test-result h2", "Blocked by the board link limit"
    assert_select "#test-result", { text: /Queue reason/, count: 0 }
    BoardSetting.current.update!(read_only: true)
    check("#{body} #{title}", author: "recent")
    assert_select "#test-result h2", "Posting is paused"
  end

  test "age and post thresholds, paused settings and independent first post review" do
    SpamSetting.current.update!(new_member_days: 7, new_member_posts: 1, new_member_links: 0, domains: "blocked.test")
    BoardSetting.current.update!(review_first_post: true)
    sign_in @owner
    check("https://one.test", author: "recent")
    assert_select "#test-result h2", "No hold under the checks tested"
    check("https://one.test", author: "first")
    assert_select "#test-result strong", "Queue reason · New member link limit"
    assert_select "#test-result", /requires review of first posts/
    SpamSetting.current.update!(new_member_days: 0)
    check("https://one.test", author: "first")
    assert_select "#test-result h2", "Held for first-post review"
    SpamSetting.current.update!(enabled: false)
    check("https://blocked.test", author: "first")
    assert_select "#test-result h2", "Held for first-post review"
    assert_select "#test-result", /Extra spam protection is paused/
    assert_select "#test-result dt", { text: "Matched domains", count: 0 }
    BoardSetting.current.update!(links_per_post: 0)
    check("https://blocked.test", author: "first")
    assert_select "#test-result h2", "Blocked by the board link limit"
  end

  test "URLs in ordinary prose and non-ASCII paths use the same domain match across surfaces" do
    SpamSetting.current.update!(domains: "blocked.test")
    sign_in @owner
    ["https://blocked.test,", "https://sub.blocked.test!", "https://blocked.test/mañana",
      "[a](https://BLOCKED.test/hello?name=café)", "https://blocked.test:8443/path"].each do |address|
      check("See #{address} please")
      assert_select "#test-result dd", "blocked.test"
      assert_equal "domain", SpamProtection.post_signal(@writer, [address], "fingerprint")
      assert_raises(SpamProtection::Blocked) { SpamProtection.check_chat!(@writer, address, ChatLine.none) }
    end
    ["https://blocked.test.other.test", "https://other.test/blocked.test", "https://notblocked.test",
      "https://blocked.test@other.test", "https://"].each do |address|
      check(address)
      assert_select "#test-result h2", "No hold under the checks tested"
      assert_nil SpamProtection.post_signal(@writer, [address], "fingerprint")
    end
  end

  test "samples are escaped, filtered from Rails parameters, never read from a URL or saved on the board" do
    sign_in @owner
    body = "private-example </textarea><img src='https://outside.test/'>"
    title = "private-title <script>clicked()</script>"
    assert_no_difference %w[SpamSetting.count BoardSetting.count Post.count SpamActivity.count SpamRule.count] do
      check(body, title: title)
      assert_response :success
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_equal "[FILTERED]", request.filtered_parameters["spam_sample"]
      assert_select "#spam_sample_body", body
      assert_select "#spam_sample_title[value=?]", title
      refute_includes response.body, "<script>clicked"
      refute_includes response.body, "<img src='https://outside.test/"
      get admin_spam_test_path, params: { spam_sample: { body: "should-not-be-used" } }
      assert_select "#test-result", count: 0
      refute_match(/private-example|private-title|should-not-be-used/, response.body)
    end
  end

  test "Spanish validation and unexpected shapes do not expose an answer" do
    @owner.update!(locale: "es-ES")
    sign_in @owner
    check("hola")
    assert_response :success
    assert_select "h1", "Probar un mensaje"
    refute_match(/translation_missing/, response.body)
    check("x" * 10_001)
    assert_response :unprocessable_content
    assert_select "[role=alert]", /No se ha comprobado el ejemplo/
    assert_select "#test-result", count: 0
    check("valid", title: "x" * 121)
    assert_response :unprocessable_content
    check("   ")
    assert_response :unprocessable_content
    check(["array"])
    assert_response :bad_request
    check("text", author: "owner")
    assert_response :bad_request
  end

  private

  def check(body, title: "", author: "established")
    post admin_spam_test_path, params: { spam_sample: { body: body, title: title, author: author } }
  end

  def word(literal, enabled: true)
    id = ImportedHistory.count + 1
    row = BoardMove::HistoryRecord.build({ "kind" => "word_rule", "table" => "badwords", "time" => 0,
      "id" => id, "data" => { "bid" => id, "badword" => literal, "regex" => 0, "replacement" => "original-replacement" } },
      engine: "mybb18", origin: SecureRandom.hex(16))
    BoardMove::HistoryImport.new("earlier").add(row, issues: [])
    entry = ImportedHistory.find_by!(origin: row.fetch("origin"))
    SpamRule.create!(kind: entry.kind, imported_history: entry, literal: literal, editor: @owner, enabled: enabled)
    entry
  end
end
