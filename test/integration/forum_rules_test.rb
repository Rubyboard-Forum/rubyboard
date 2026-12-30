require "test_helper"

class ForumRulesTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Owner", role: "owner")
    @reader = create_member(name: "Reader")
    category = Category.create!(name: "Club")
    @forum = category.forums.create!(name: "Outdoors", access_mode: "public")
    @other = category.forums.create!(name: "Indoors")
    @topic = @forum.start_topic(@reader, "Walk", "Meet at nine.")
  end

  test "imported rules require owner review with no draft or source visibility and keep exact evidence" do
    rule = import_rule
    assert_equal pending, rule.reload.candidate
    assert_equal original, rule.original
    assert_not rule.public?
    raw = ForumRule.connection.select_one("SELECT label, original, pending_presentation FROM forum_rules WHERE id = #{rule.id}")
    assert_not_includes raw.values.join, "Original private markup"
    assert_not_includes raw.values.join, "Proposed walk rules"
    assert_not_includes raw.values.join, rule.label
    assert_equal pending, rule.transfer_row.fetch("presentation")
    get forum_path(@forum)
    assert_response :success
    assert_not_includes response.body, "Proposed walk rules"
    assert_not_includes response.body, "Original private markup"
    get forum_rules_path(@forum)
    assert_response :not_found
    get edit_admin_forum_rule_path(rule)
    assert_redirected_to new_session_path
    sign_in(@reader)
    get edit_admin_forum_rule_path(rule)
    assert_response :forbidden
    post publish_admin_forum_rule_path(rule), params: { confirm: "1", version: rule.lock_version }
    assert_response :forbidden
    patch admin_forum_rule_path(rule), params: { forum_rule: pending }
    assert_response :forbidden
    get topic_path(@topic)
    assert_not_includes response.body, "Proposed walk rules"
    get new_forum_topic_path(@forum)
    assert_not_includes response.body, "Proposed walk rules"

    delete session_path
    sign_in(@owner)
    get edit_admin_forum_rule_path(rule)
    assert_response :success
    assert_select "#publish-confirm"
    assert_select ".forum-rule-original pre", text: original.fetch("rules")
    assert_select ".forum-rule-original img", count: 0
    assert_select "section .forum-rule-text", text: pending.fetch("body")
    post publish_admin_forum_rule_path(rule), params: { version: rule.lock_version }
    assert_response :unprocessable_content
    assert_not rule.reload.public?
    publish(rule)
    assert rule.reload.public?
    assert_equal pending, rule.transfer_row.fetch("presentation")
    assert_equal original, rule.transfer_row.fetch("original")
    delete session_path
    get forum_path(@forum)
    assert_response :success
    assert_select ".forum-rule-notice .forum-rule-text", text: pending.fetch("body")
    assert_select ".forum-rule-notice img", count: 0
    assert_not_includes response.body, "Original private markup"
    get topic_path(@topic)
    assert_select "#discussion-rules .forum-rule-text", text: pending.fetch("body")
    get forum_rules_path(@forum)
    assert_response :success
    assert_select ".forum-rule-text", pending.fetch("body")
    @forum.update!(access_mode: "members")
    get forum_rules_path(@forum)
    assert_response :not_found
    sign_in(@reader)
    get forum_rules_path(@forum)
    assert_response :success
    @forum.update!(access_mode: "staff")
    get forum_rules_path(@forum)
    assert_response :not_found
    get forum_path(@forum)
    assert_response :not_found
  end

  test "preparation survives private transfer separately while existing publication remains active" do
    rule = import_rule
    sign_in(@owner)
    publish(rule)
    previous_version = rule.reload.lock_version
    draft = presentation("inline", "Second draft")
    patch admin_forum_rule_path(rule), params: { version: previous_version.to_s, forum_rule: draft }
    assert_redirected_to edit_admin_forum_rule_path(rule)
    assert_equal pending, rule.reload.published_presentation
    assert_equal draft, rule.prepared_presentation
    assert_equal draft, rule.transfer_row.fetch("prepared")
    assert_equal pending, rule.transfer_row.fetch("presentation")
    row = rule.transfer_row.merge("forum" => @other.id)
    returned = ForumRule.import!(row, source: "later", forum_id: @other.id)
    assert_not returned.public?
    assert_equal pending, returned.pending_presentation
    assert_equal draft, returned.prepared_presentation
    assert_equal row, returned.transfer_row
    get edit_admin_forum_rule_path(returned)
    assert_select "#previous-confirm"
    assert_select "#publish-confirm"
    assert_select "section .forum-rule-text", text: pending.fetch("body")
    assert_select "section .forum-rule-text", text: draft.fetch("body")
    revision = css_select("input[name=audience_revision]").first["value"]
    post publish_admin_forum_rule_path(returned), params: { version: returned.lock_version.to_s,
      audience_revision: revision, confirm: "1", use_imported: "1" }
    assert_redirected_to edit_admin_forum_rule_path(returned)
    assert_equal pending, returned.reload.published_presentation
    assert_equal draft, returned.prepared_presentation
    assert_nil returned.pending_presentation
    get forum_rules_path(@other)
    assert_select ".forum-rule-text", pending.fetch("body")
    assert_not_includes response.body, "Second draft"
    get edit_admin_forum_rule_path(rule)
    audience = css_select("input[name=audience_revision]").first["value"]
    post publish_admin_forum_rule_path(rule), params: { version: previous_version.to_s, audience_revision: audience, confirm: "1" }
    assert_response :conflict
    assert_equal pending, rule.reload.published_presentation
    @forum.update!(access_mode: "members")
    post publish_admin_forum_rule_path(rule), params: { version: rule.lock_version.to_s, audience_revision: audience, confirm: "1" }
    assert_response :conflict
    assert_equal pending, rule.reload.published_presentation
    publish(rule)
    assert_equal draft, rule.reload.published_presentation
    refute rule.transfer_row.key?("prepared")
    post withdraw_admin_forum_rule_path(rule), params: { version: rule.lock_version.to_s, confirm: "1" }
    assert_redirected_to edit_admin_forum_rule_path(rule)
    assert_nil rule.reload.transfer_row.fetch("presentation")
    assert_equal original, rule.transfer_row.fetch("original")
    get forum_rules_path(@forum)
    assert_response :not_found
    delete admin_forum_rule_path(rule), params: { version: rule.lock_version.to_s }
    assert_response :unprocessable_content
    assert ForumRule.exists?(rule.id)
    delete admin_forum_rule_path(rule), params: { version: rule.lock_version.to_s, confirm: "1" }
    assert_redirected_to admin_forum_rules_path
    refute ForumRule.exists?(rule.id)
  end

  test "each presentation mode is shown only in the intended locations" do
    rule = import_rule
    sign_in(@owner)
    {
      "forum" => [true, false, false], "compose" => [true, false, true],
      "inline" => [true, true, true], "page" => [true, false, true], "link" => [true, true, true]
    }.each do |mode, expected|
      value = presentation(mode, "Presentation #{mode}")
      patch admin_forum_rule_path(rule), params: { version: rule.reload.lock_version.to_s, forum_rule: value }
      assert_redirected_to edit_admin_forum_rule_path(rule)
      publish(rule)
      [forum_path(@forum), topic_path(@topic), new_forum_topic_path(@forum)].zip(expected).each_with_index do |(path, visible), index|
        get path
        assert_response :success
        selector = index == 1 ? "#discussion-rules" : ".forum-rule-notice"
        assert_select selector, count: visible ? 1 : 0
        if visible && mode == "page"
          assert_select "#{selector} a[href=?]", forum_rules_path(@forum)
          assert_select "#{selector} .forum-rule-text", count: 0
        elsif visible && mode == "link"
          assert_select "#{selector} a[href=?][rel=?]", value.fetch("link"), "nofollow noreferrer noopener"
        end
      end
      if mode == "compose" || mode == "page"
        get topic_path(@topic)
        assert_select "#reply .forum-rule-notice", count: 1
      elsif mode == "inline" || mode == "link"
        get topic_path(@topic)
        assert_select "#reply a[href='#discussion-rules']"
      end
    end
  end

  test "local creation and validation reject unsafe links and do not publish drafts" do
    sign_in(@owner)
    get new_admin_forum_rule_path(forum_id: @forum.id)
    assert_response :success
    assert_select "select[name='forum_rule[mode]'] option", count: 5
    assert_no_difference "ForumRule.count" do
      ["javascript:alert(1)", "//example.test", "https://user:pass@example.test", "https://example.test/ spaced", "https:\\evil.test"].each do |url|
        post admin_forum_rules_path(forum_id: @forum.id), params: { forum_rule: presentation("link", "Unsafe").merge("link" => url) }
        assert_response :unprocessable_content
      end
    end
    post admin_forum_rules_path(forum_id: @forum.id), params: { forum_rule: presentation("page", "Local text") }
    rule = ForumRule.find_by!(forum_id: @forum.id)
    assert_redirected_to edit_admin_forum_rule_path(rule)
    assert_equal "rubyboard", rule.engine
    assert_equal({}, rule.reload.original)
    assert_nil rule.transfer_row.fetch("presentation")
    assert_equal presentation("page", "Local text"), rule.transfer_row.fetch("prepared")
    assert_not rule.public?
    get forum_rules_path(@forum)
    assert_response :not_found
    get new_admin_forum_rule_path(forum_id: @forum.id)
    assert_redirected_to edit_admin_forum_rule_path(rule)
    publish(rule)
    get forum_rules_path(@forum)
    assert_select ".forum-rule-text", text: "Local text"
    @other.destroy!
    # The unique destination association permits one rule per discussion.
    assert_raises(ActiveRecord::RecordNotUnique) { ForumRule.import!(source_row, source: "other", forum_id: @forum.id) }
  end

  test "detached evidence is paginated, private, immutable and explicitly clearable" do
    row = source_row.merge("scope" => "category", "forum" => 0, "presentation" => nil)
    26.times { |id| ForumRule.import!(row.merge("origin_id" => id + 1), source: "clubs", forum_id: nil) }
    rule = ForumRule.order(:id).last
    sign_in(@reader)
    get admin_forum_rules_path(source: "clubs")
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    get admin_forum_rules_path(source: "clubs")
    assert_response :success
    assert_select ".rank-row", count: 25
    assert_select ".pages a[rel=next][href=?]", admin_forum_rules_path(source: "clubs", page: 2)
    get admin_forum_rules_path(source: "clubs", page: 2)
    assert_select ".rank-row", count: 1
    get edit_admin_forum_rule_path(rule)
    assert_response :success
    assert_select ".forum-rule-original pre", text: original.fetch("rules")
    assert_select "#publish-confirm", count: 0
    assert_select ".forum-rule-editor", count: 0
    patch admin_forum_rule_path(rule), params: { version: rule.lock_version.to_s, forum_rule: pending }
    assert_response :conflict
    post publish_admin_forum_rule_path(rule), params: { version: rule.lock_version.to_s, confirm: "1" }
    assert_response :conflict
    assert_nil rule.reload.transfer_row.fetch("presentation")
    delete admin_forum_rule_path(rule), params: { version: rule.lock_version.to_s, confirm: "1" }
    refute ForumRule.exists?(rule.id)
  end

  test "Spanish owners and readers see localized rule controls" do
    @owner.update!(locale: "es-ES")
    rule = import_rule
    sign_in(@owner)
    get edit_admin_forum_rule_path(rule)
    assert_select "h1", "Normas de Outdoors"
    assert_select "summary.bar", "Normas originales importadas (privadas)"
    assert_select ".forum-rule-editor label[for=forum_rule_body]", "Texto de las normas"
    assert_select "input[type=submit][value=?]", "Publicar normas"
    publish(rule)
    assert_equal "Se han publicado las normas del foro.", flash[:notice]
    get forum_rules_path(@forum)
    assert_select ".heading a", "Visitar foro"
  end

  private

  def original
    { "rules" => "Original private markup <img src='http://example.test/file'>", "rulestitle" => "Old title", "rulestype" => 1 }
  end

  def pending = presentation("inline", "Proposed walk rules <img src='http://example.test/draft'>")

  def presentation(mode, text)
    { "mode" => mode, "title" => "Club rules", "body" => mode == "link" ? "" : text,
      "link" => mode == "link" ? "https://example.test/rules" : "" }
  end

  def source_row
    { "type" => "forum_rule", "scope" => "discussion", "forum" => 1, "engine" => "mybb18", "origin_id" => 15,
      "label" => "Old forum name", "original" => original, "presentation" => pending }
  end

  def import_rule
    ForumRule.import!(source_row, source: "oldclub", forum_id: @forum.id)
  end

  def publish(rule)
    get edit_admin_forum_rule_path(rule)
    assert_response :success
    revision = css_select("input[name=audience_revision]").first["value"]
    post publish_admin_forum_rule_path(rule), params: { version: rule.reload.lock_version.to_s,
      audience_revision: revision, confirm: "1" }
    assert_redirected_to edit_admin_forum_rule_path(rule)
  end
end
