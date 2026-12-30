require "test_helper"

class SpamRulesTest < ActionDispatch::IntegrationTest
  setup do
    @registration_override = ENV.delete("RUBYBOARD_REGISTRATION")
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Ana", created_at: 20.days.ago)
    @forum = Category.create!(name: "Club").forums.create!(name: "General")
    @topic = @forum.start_topic(@owner, "Welcome", "Join us")
  end

  teardown { ENV["RUBYBOARD_REGISTRATION"] = @registration_override }

  test "only an owner may inspect a rule or create its local copy, even for a moderator" do
    sign_in @owner
    get admin_spam_settings_path
    assert_select "a[href=?]", admin_spam_rules_path, count: 0
    entry = word("shout")
    get admin_spam_settings_path
    assert_select "a[href=?]", admin_spam_rules_path
    delete session_path
    get admin_spam_rules_path
    assert_redirected_to new_session_path
    team = Group.create!(name: "Moderators")
    team.members << @writer
    @forum.forum_grants.create!(audience: "group", group: team, can_view: true, can_read: true, can_moderate: true)
    sign_in @writer
    [admin_spam_rules_path, admin_spam_rule_path(entry)].each do |path|
      get path
      assert_response :forbidden
      refute_includes response.body, "shout"
    end
    save(entry)
    assert_response :forbidden
    assert_empty SpamRule.all
    assert_raises(ForumWrite::Forbidden) { copy(entry, editor: @writer) }
    assert_empty SpamRule.all
  end

  test "one explicit, reversible copy keeps the encrypted original and a private record of edits" do
    entry = word("BaD Phrase", replacement: "<script>old()</script>")
    sign_in @owner
    get admin_spam_rules_path
    assert_select "a[href=?]", admin_spam_rule_path(entry), text: "BaD Phrase"
    get admin_spam_rule_path(entry)
    assert_select "input[name=approved_id][checked]", count: 0
    assert_select "input[type=checkbox][name='spam_rule[enabled]'][checked]", count: 0
    assert_includes response.body, "&lt;script&gt;old()&lt;/script&gt;"
    refute_includes response.body, "<script>old()"
    save(entry, approval: "")
    assert_response :unprocessable_content
    save(entry, approval: (entry.id + 1).to_s)
    assert_response :unprocessable_content
    assert_empty SpamRule.all
    save(entry, enabled: "0")
    assert_redirected_to admin_spam_rule_path(entry)
    refute SpamRule.flagged?(["bad phrase"])
    rule = SpamRule.sole
    assert_equal [["BaD Phrase", false, @owner.id]], rule.edits.pluck(:literal, :enabled, :editor_id)
    save(entry, literal: "new")
    assert_response :conflict
    save(entry, revision: rule.revision, literal: "New    Phrase")
    assert_response :see_other
    follow_redirect!
    assert_select "h2", "Last 20 changes"
    assert_includes response.body, "New Phrase"
    save(entry, revision: "0", literal: "stale")
    assert_response :conflict
    rule.reload
    assert_equal "New Phrase", rule.literal
    assert SpamRule.flagged?(["My NEW\n   phrase!"])
    assert_equal "BaD Phrase", entry.reload.fields.fetch("word")
    refute_includes rule.literal_before_type_cast, rule.literal
    refute_includes rule.folded_before_type_cast, "new phrase"
    refute_includes rule.edits.order(:id).last.literal_before_type_cast, rule.literal
    save(entry, revision: rule.revision, literal: rule.literal, enabled: "0")
    assert_response :see_other
    assert_equal 3, rule.edits.count
    refute SpamRule.flagged?(["new phrase"])
    get admin_spam_rules_path(local: 1)
    assert_select ".reason-row", /Disabled/
  end

  test "nonliteral archive rows stay inert and owner-supplied values cannot turn them into rules" do
    entries = [word("ab.*"), word("<script>bad()</script>"), word("ok", regex: 1), word("ok", regex: nil),
      reserved("Bad%"), reserved("Error*"), reserved("invalid name")]
    sign_in @owner
    entries.each do |entry|
      get admin_spam_rule_path(entry)
      assert_response :success
      assert_select "input[name=approved_id]", count: 0
      refute_includes response.body, "<script>bad()"
      save(entry, literal: "replacement")
      assert_response :not_found
    end
    unrelated = history("phpbb33", "words", "word_rule", "word" => "x", "replacement" => "y")
    blocked = word("ok")
    ["*", "a\nb", "bad\u202Evalue", "<i>ad</i>", "x" * 121].each do |literal|
      save(blocked, literal: literal)
      assert_response :unprocessable_content
    end
    save(blocked, approval: unrelated.id.to_s)
    assert_response :unprocessable_content
    save(blocked, enabled: "yes")
    assert_response :bad_request
    assert_empty SpamRule.all
  end

  test "case and Unicode equivalents collide even with disabled copies, with a separate namespace for names" do
    copy(word("Café   Club"), enabled: false)
    sign_in @owner
    duplicate = word("cafe\u0301 CLUB", regex: 0)
    save(duplicate)
    assert_response :unprocessable_content
    assert_select "[role=alert]", /already uses/
    save(duplicate, literal: "cafe")
    assert_response :see_other
    save(reserved("Cafe"))
    assert_response :see_other
    assert_equal 3, SpamRule.count
    assert_equal 3, SpamRule::Edit.count
  end

  test "forum words are literal, case insensitive and bounded, with no change to mail, chat or owner posts" do
    entry = word("C++", regex: 0)
    refute SpamRule.flagged?(["C++"])
    copy(entry)
    copy(word("a.b"))
    copy(word("arte"))
    ["C", "CCC", "aXb", "parte", "artefact", "arte_1"].each { |text| refute SpamRule.flagged?([text]) }
    ["C++!", "(a.b)", "ARTE."].each { |text| assert SpamRule.flagged?([text]) }
    assert_nil SpamProtection.post_signal(@owner, ["C++"], "digest")
    assert_nil SpamProtection.check_message!(@writer, @owner, "C++", PrivateMessage.none)
    assert_nil SpamProtection.check_chat!(@writer, "C++", ChatLine.none)
    @writer.update!(created_at: 1.day.ago)
    assert_equal "word_rule", SpamProtection.post_signal(@writer, ["C++"], "digest")
    SpamSetting.current.update!(enabled: false)
    assert_nil SpamProtection.post_signal(@writer, ["C++"], "digest")
  end

  test "an established member's exact reply waits once with a filterable reason until an independent decision" do
    copy(word("Antigua", replacement: "DO NOT INSERT"))
    sign_in @writer
    input = { body: "La ANTIGUA palabra", submission_key: SecureRandom.uuid }
    assert_no_difference %w[Post.count Alert.count] do
      post topic_posts_path(@topic), params: input.merge(intent: "preview")
      assert_response :success
      assert_empty PostReview.all
      2.times do
        post topic_posts_path(@topic), params: input
        assert_redirected_to my_submissions_path
      end
    end
    item = PostReview.pending.sole
    assert_equal "word_rule", item.spam_signal
    assert_equal input[:body], item.fields[:body]
    assert_equal 1, SpamActivity.where(surface: "post_review", signal: "word_rule").sum(:total)
    assert_raises(ForumWrite::Forbidden) { item.decide!(@writer, "approved", "own") }
    delete session_path
    sign_in @owner
    get admin_spam_settings_path
    path = post_reviews_path(filter: "flagged", signal: "word_rule")
    assert_select "a[href=?]", path
    get path
    assert_includes response.body, "Matched a forum word rule"
    refute_includes response.body, "DO NOT INSERT"
    patch post_review_path(item), params: { decision: "approved", reason: "Useful example" }
    assert_equal input[:body], Post.find(item.reload.post_id).body
  end

  test "member edits can retain approved words but cannot introduce a different match" do
    copy(word("First"))
    copy(word("second", regex: 0))
    reply = @topic.posts.create!(member: @writer, body: "First example")
    sign_in @writer
    patch post_path(reply), params: { body: "First correction", revision_number: 0 }
    assert_response :see_other
    patch post_path(reply), params: { body: "First correction and second", revision_number: 1 }
    assert_response :unprocessable_content
    assert_includes response.body, "a word that needs review"
    assert_equal "First correction", reply.reload.body
    assert_equal 1, SpamActivity.where(surface: "post_edit", signal: "word_rule").sum(:total)
    patch profile_path, params: { member: { signature: "My second example" } }
    assert_response :see_other
    assert_equal "My second example", @writer.reload.signature
  end

  test "the enabled word limit is independent of names, inactive copies and the original archive" do
    SpamRule::MAX_WORDS.times { |n| copy(word("word#{n}")) }
    copy(reserved("Host2"))
    additional = copy(word("wordextra"), enabled: false)
    sign_in @owner
    save(additional.imported_history, revision: additional.revision)
    assert_response :unprocessable_content
    assert_select "[role=alert]", /enable up to/
    refute additional.reload.enabled?
    save(SpamRule.first.imported_history, revision: "0", enabled: "0")
    assert_response :see_other
    save(additional.imported_history, revision: additional.revision)
    assert_response :see_other
    assert additional.reload.enabled?
  end

  test "new topic title and poll choices also go to review" do
    copy(word("Sample"))
    sign_in @writer
    [{ body_title: "A sample" }, { poll_question: "Pick one?", poll_options: "First\nsample" }].each do |attributes|
      post forum_topics_path(@forum), params: { body_title: "Choices", body: "Hello", submission_key: SecureRandom.uuid }.merge(attributes)
      assert_redirected_to my_submissions_path
      item = PostReview.pending.sole
      assert_equal "word_rule", item.spam_signal
      item.withdraw!(@writer)
    end
    assert_equal 1, Topic.count
  end

  test "an exact name rule covers email-less, approved, verified and invited signups without costing a slot or link" do
    copy(reserved("New-Host"))
    credentials = { name: " NEW-host ", password: "a good passphrase", password_confirmation: "a good passphrase" }
    token = nil
    %w[automatic approval open invite].each do |mode|
      RegistrationSetting.configure!(mode, daily_limit: 1)
      mail = RegistrationSetting::MAIL_ENABLED.include?(mode)
      if mail
        invitation, token = Invitation.issue!("reader@example.test", inviter: (@owner if mode == "invite"))
      end
      assert_no_difference ["Member.count", "RegistrationCount.used", "Invitation.count"] do
        post registration_path, params: (mail ? credentials.merge(token: token) : credentials)
        assert_response :unprocessable_content
        assert_includes response.body, "That name is reserved"
        assert_equal invitation, Invitation.for_token(token) if mail
      end
    end
    assert_equal 4, SpamActivity.where(surface: "registration", signal: "reserved_name").sum(:total)
    post registration_path, params: credentials.merge(token: token, name: "new-hosts")
    assert_redirected_to new_session_path
    assert_equal 1, RegistrationCount.used
    refute Invitation.for_token(token)
  end

  test "a name already in use is grandfathered but changing to another reserved name is blocked" do
    copy(reserved("Ana"))
    copy(reserved("Tech"))
    sign_in @writer
    patch profile_path, params: { member: { name: "Ana", signature: "Hello" } }
    assert_response :see_other
    assert_equal "Hello", @writer.reload.signature
    patch profile_path, params: { member: { name: "tech", signature: "Changed" } }
    assert_response :unprocessable_content
    assert_includes response.body, "That name is reserved"
    assert_equal ["Ana", "Hello"], @writer.reload.values_at(:name, :signature)
    SpamSetting.current.update!(enabled: false)
    patch profile_path, params: { member: { name: "tech" } }
    assert_response :see_other
    assert_equal "tech", @writer.reload.name
  end

  test "Spanish owner can page and return to the same filtered list" do
    @owner.update!(locale: "es-ES")
    20.times { |index| reserved("Name#{index}") }
    word("extra")
    entry = reserved("Secured")
    sign_in @owner
    get admin_spam_rules_path(kind: "name_rule", page: 2)
    assert_select ".reason-row", count: 1
    assert_select "h1", "Palabras y nombres importados"
    path = admin_spam_rule_path(entry, kind: "name_rule", page: 2)
    assert_select "a[href=?]", path, text: "Revisar"
    get path
    assert_select "form[action=?]", path
    refute_match(/translation_missing/, response.body)
    patch path, params: attributes(entry)
    assert_redirected_to path
    follow_redirect!
    assert_includes response.body, "Se ha guardado la regla local."
    assert_select "a[href=?]", admin_spam_rules_path(page: 2, kind: "name_rule", anchor: "imported_history_#{entry.id}")
  end

  private

  def word(literal, replacement: "", regex: :phpbb)
    if regex == :phpbb
      history("phpbb33", "words", "word_rule", "word" => literal, "replacement" => replacement)
    else
      history("mybb18", "badwords", "word_rule", { "badword" => literal, "replacement" => replacement, "regex" => regex }.compact)
    end
  end

  def reserved(literal)
    history("phpbb30", "disallow", "name_rule", "disallow_username" => literal)
  end

  def history(engine, table, kind, fields)
    id = ImportedHistory.count + 1
    key = { "words" => "word_id", "disallow" => "disallow_id", "badwords" => "bid" }.fetch(table)
    record = BoardMove::HistoryRecord.build({ "kind" => kind, "table" => table, "time" => 0,
      "id" => id, "data" => fields.merge(key => id) }, engine: engine, origin: SecureRandom.hex(16))
    BoardMove::HistoryImport.new("earlier").add(record, issues: [])
    ImportedHistory.find_by!(origin: record["origin"])
  end

  def copy(entry, enabled: true, editor: @owner)
    SpamRule.create!(kind: entry.kind, imported_history: entry, literal: SpamRule.original(entry).literal, editor: editor, enabled: enabled)
  end

  def attributes(entry, approval: entry.id.to_s, enabled: "1", revision: "new", literal: SpamRule.original(entry).literal)
    { approved_id: approval, revision: revision, spam_rule: { enabled: enabled, literal: literal } }
  end

  def save(entry, **fields)
    patch admin_spam_rule_path(entry), params: attributes(entry, **fields)
  end
end
