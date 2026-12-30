require "test_helper"

class PostCitationsTest < ActionDispatch::IntegrationTest
  setup do
    @author = create_member(name: "Maple")
    @forum = Category.create!(name: "Club").forums.create!(name: "News")
    @original = @forum.start_topic(@author, "Old newsletter", "First issue")
    @target = @original.posts.first
    @topic = @forum.start_topic(@author, "Recollections", "A long time ago")
    @reply = reply("Café\n[quote=Maple]First issue[/quote]")
  end

  test "links use local targets and the original author label in nested quotes and prints" do
    inside = @original.posts.create!(member: @author, body: "Second issue")
    nested = reply('📖 [quote="René & Jo"]One [quote=<b>Bob</b>]Two[/quote][/quote]')
    cite(nested, @target)
    cite(nested, inside, position: 1)
    reply("[quote=https://example.com/posts/1]Unmapped[/quote]")
    each_view do
      assert_select ".body cite a", 2
      assert_select "#post-#{nested.id} .body blockquote > cite a[href=?][title=?]",
        post_path(@target), "View quoted post", text: "René & Jo"
      assert_select "#post-#{nested.id} blockquote blockquote > cite a[href=?]", post_path(inside), text: "<b>Bob</b>"
      assert_select "cite b, cite a[href^=http]", 0
      assert_not_includes response.body, @original.title
    end
    assert_not_includes PostMarkup.render(nested.body, nested.markup), post_path(@target)
  end

  test "quoted posts follow a move and current access controls for guests and signed-in readers" do
    cite(@reply, @target)
    members = @forum.category.forums.create!(name: "Clubhouse", access_mode: "members")
    destination = members.start_topic(@author, "Private meeting", "Agenda")
    @target.update!(topic: destination)
    each_view do
      assert_select "cite", "Maple"
      assert_select "cite a", 0
      assert_not_includes response.body, post_path(@target)
      assert_not_includes response.body, destination.title
    end
    sign_in(create_member(name: "Olmo", locale: "es-ES"))
    each_view do
      assert_select "cite a[href=?][title=?]", post_path(@target), "Ver mensaje citado"
      assert_not_includes response.body, destination.title
    end
    get post_path(@target)
    assert_redirected_to topic_path(destination, page: 1, anchor: "post-#{@target.id}")
    members.update!(access_mode: "staff")
    each_view { assert_select "cite a", 0 }
    get post_path(@target)
    assert_response :not_found
  end

  test "hiding the target drops the link even when its topic remains visible" do
    @original.posts.create!(member: @author, body: "Still visible")
    cite(@reply, @target)
    owner = create_member(name: "Host", role: "owner")
    hidden = PostRemoval.change!(@target, actor: owner, revision: PostRemoval.revision(@target), reason: "In review", restore: false)
    each_view { assert_select "cite a", 0 }
    PostRemoval.change!(hidden, actor: owner, revision: PostRemoval.revision(hidden), reason: "Reviewed", restore: true)
    each_view { assert_select "cite a[href=?]", post_path(@target) }
    assert_difference "PostCitation.count", -1 do
      @target.reload.destroy!
    end
    each_view { assert_select "cite a", 0 }
  end

  test "editing the quoted passage in place does not reuse an old offset" do
    cite(@reply, @target)
    each_view { assert_select "cite a", 1 }
    @reply.revise!(@author, @reply.body.sub("First", "Other"), revision: 0)
    each_view do
      assert_select "cite", "Maple"
      assert_select "cite a", 0
    end
    assert_difference("PostCitation.count", -1) { @reply.destroy! }
  end

  test "one page query covers many references, while invalid offsets cannot create links" do
    cite(@reply, @target, offset: 0)
    5.times { |i| cite(reply("[quote=Maple]Issue #{i}[/quote]"), @target) }
    [topic_path(@topic), print_topic_path(@topic)].each do |url|
      PostCitation.lease_connection.clear_query_cache
      assert_queries_match(/FROM "post_citations"/, count: 1) { get url }
      assert_select ".body cite a", 5
      assert_select "#post-#{@reply.id} cite a", 0
    end
  end

  private

  def each_view
    [topic_path(@topic), print_topic_path(@topic)].each do |url|
      get url
      assert_response :success
      yield
    end
  end

  def reply(body)
    @topic.posts.create!(member: @author, body: body, markup: "bbcode")
  end

  def cite(post, target, position: 0, offset: nil)
    PostCitation.create!(post_id: post.id, quoted_post_id: target.id,
      byte_offset: offset || PostMarkup.quote_offsets(post.body, post.markup).fetch(position),
      body_sha256: Digest::SHA256.hexdigest(post.body))
  end
end
