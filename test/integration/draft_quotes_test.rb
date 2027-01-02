require "test_helper"

class DraftQuotesTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host")
    @writer = create_member(name: "Lou")
    @forum = Category.create!(name: "Radio").forums.create!(name: "FM")
    @topic = @forum.start_topic(@owner, "Antennas", "First post")
    @first = @topic.posts.first
    @second = @topic.posts.create!(member: @owner, body: "Second post")
    @path = topic_posts_path(@topic)
    @chosen = [@second.id.to_s, @first.id.to_s]
    @form = { submission_key: SecureRandom.uuid, markup: "markdown", body: "", quote_ids: @chosen }
    sign_in @writer
  end

  test "picks alone make a private draft and restore in selection order on a different page and device" do
    BoardSetting.current.update!(posts_per_page: 1)
    post @path, params: @form.merge(intent: "save"), as: :json
    assert_response :success
    draft = Draft.sole
    assert_equal @chosen, draft.reply_context["quote_ids"]
    assert_empty draft.body
    phone = open_session
    phone.sign_in @writer
    phone.get drafts_path
    phone.assert_select ".saved-quotes", /2 quotes selected/
    assert_equal [post_path(@second), post_path(@first)], phone.css_select(".saved-quotes a").map { |link| link["href"] }
    phone.get topic_path(@topic, page: 2)
    assert_equal @chosen, phone.css_select(".quote-picks input").map { |input| input["value"] }
    assert_equal %w[2 1], phone.css_select(".quote-picks input").map { |input| input["data-number"] }
    @first.update!(body: "Updated first post")
    phone.post @path, params: { intent: "quotes", quote_ids: @chosen }, as: :json
    phone.assert_response :success
    result = phone.response.parsed_body.fetch("quotes")
    assert_equal @chosen, result.map { |quote| quote["id"] }
    assert_equal [@second, @first].map { |post| Composition.quote(post) }, result.map { |quote| quote["source"] }

    # Publishing without first acting on the tray cannot lose these picks.
    fields = @form.merge(draft_version: draft.version, body: "My note")
    phone.post @path, params: fields
    phone.assert_response :unprocessable_content
    phone.assert_select ".quote-picks input", 2
    phone.post @path, params: fields.merge(intent: "insert_quotes")
    phone.assert_response :success
    phone.assert_select ".quote-picks input", 0
    body = phone.css_select("#body").first.text.delete_prefix("\n")
    assert_equal "My note\n\n" + result.pluck("source").join, body
    phone.post @path, params: fields.except(:quote_ids).merge(body: body)
    phone.assert_response :see_other
    assert_equal body, @topic.posts.last.body
    assert_empty Draft.all
  end

  test "clearing an empty selection does not clear a reply link or another device's changes" do
    post @path, params: @form.merge(intent: "save", reply_to_id: @first.id), as: :json
    original = @form.merge(draft_version: Draft.sole.version)
    post @path, params: original.except(:quote_ids).merge(intent: "save", reply_to_id: @first.id), as: :json
    assert_equal({ "reply_to_id" => @first.id }, Draft.sole.reply_context)
    post @path, params: original.merge(intent: "save"), as: :json
    assert_response :conflict
    assert_equal({ "reply_to_id" => @first.id }, Draft.sole.reply_context)
    post @path, params: @form.except(:quote_ids).merge(intent: "save", draft_version: Draft.sole.version), as: :json
    assert_response :success
    assert_empty Draft.all
  end

  test "a hidden or moved selection disappears without revealing its old text or new forum" do
    post @path, params: @form.merge(intent: "save", reply_to_id: @second.id), as: :json
    hidden = @forum.category.forums.create!(name: "Confidential", access_mode: "staff")
    private_topic = hidden.start_topic(@owner, "Private meeting", "Meeting notes")
    @second.update!(topic: private_topic)
    get drafts_path
    assert_select ".saved-quotes a", count: 1
    assert_select "a[href='#{post_path(@second)}']", 0
    get topic_path(@topic)
    assert_select ".quote-picks input", 1
    assert_select ".reply-target input[checked]", 0
    assert_select ".notice", /no longer available/
    assert_not_includes response.body, @second.body
    assert_not_includes response.body, private_topic.title
    post @path, params: { intent: "quotes", quote_ids: @chosen }, as: :json
    assert_equal [@first.id.to_s], response.parsed_body["quotes"].pluck("id")
    @topic.posts.create!(member: @owner, body: "A live reply")
    @first.update!(removed_at: Time.current)
    post @path, params: { intent: "quotes", quote_ids: @chosen }, as: :json
    assert_empty response.parsed_body["quotes"]
  end

  test "malformed selections never turn into arbitrary post lookups or change a draft" do
    other = @forum.start_topic(@owner, "Elsewhere", "Elsewhere post").posts.first
    too_many = (1..Composition::MAX_QUOTES + 1).map(&:to_s)
    [@first.id, [@first.id.to_s] * 2, ["-1"], [other.id.to_s], [""], [{}], ["9" * 19], too_many].each do |ids|
      post @path, params: @form.merge(intent: "save", quote_ids: ids), as: :json
      assert_response :unprocessable_content
      post @path, params: { intent: "quotes", quote_ids: ids }, as: :json
      assert_response :success
      assert_empty response.parsed_body["quotes"]
    end
    assert_empty Draft.all
  end
end
