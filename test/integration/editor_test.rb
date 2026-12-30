require "test_helper"

class EditorTest < ActionDispatch::IntegrationTest
  setup do
    @member = create_member(name: "Weaver")
    @forum = Category.create!(name: "Crafts").forums.create!(name: "Workshops")
    sign_in(@member)
  end

  test "the visual editor is an enhancement over the source form, including on edits" do
    topic = @forum.start_topic(@member, "Patterns", "A knot")
    [new_forum_topic_path(@forum), topic_path(topic), edit_post_path(topic.posts.first)].each do |url|
      get url
      assert_response :success
      assert_select "form#composer textarea#body[required]:not([hidden])"
      assert_select "#composer select#markup option", count: 3
      assert_select ".editor-mode[hidden] .visual-toggle", text: "Visual"
      assert_select ".editor-mode[hidden] .source-toggle", text: "Source"
      assert_select ".smiley-picker[hidden] [data-smiley]", count: Smilies::NAMES.size
      assert_select "script[src^='/visual.js'][defer]"
    end
  end

  test "a saved draft stays inert when loading a formatted document" do
    text = '**Knots** </template><img src=x onerror=bad> </textarea><script>bad()</script> :))'
    post forum_topics_path(@forum), params: { intent: "save", markup: "markdown",
      body: text, submission_key: SecureRandom.uuid }
    get new_forum_topic_path(@forum)
    assert_select "#composer img, #composer script, [onerror]", 0
    assert_select "template.initial-document strong", text: "Knots"
    assert_select "template.initial-document .smiley[aria-label=Laugh]"
    assert_equal text, Nokogiri::HTML5(response.body).at_css("#body").text
  end

  test "a no-script quote that would overflow the editor leaves the whole draft available" do
    topic = @forum.start_topic(@member, "Patterns", "The smallest knot goes last.")
    body = "x" * 10_000
    post topic_posts_path(topic), params: { intent: "save", body: body, submission_key: SecureRandom.uuid }
    draft = Draft.sole

    get topic_path(topic, quote: topic.posts.first.id, anchor: "reply")
    assert_response :ok
    assert_select "[role=alert]", text: I18n.t("editor.js.quote_limit")
    assert_select "#body", text: body
    assert_equal body, draft.reload.body
  end

  test "quoted attribution and editor labels follow the member's language" do
    @member.update!(locale: "es-ES")
    topic = @forum.start_topic(@member, "Patrones", "Este es mi punto favorito.")

    get topic_path(topic, quote: topic.posts.first.id, anchor: "reply")
    assert_response :ok
    assert_select "label[for=body]", text: "Mensaje"
    assert_select "#body", text: /> Weaver escribió:\n> Este es mi punto favorito\./
    assert_select ".smiley-picker [data-pack=All]", text: "Todos"
  end
end
