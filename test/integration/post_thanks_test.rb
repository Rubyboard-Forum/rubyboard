require "test_helper"

class PostThanksTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Writer")
    @reader = create_member(name: "Reader")
    @other = create_member(name: "Other")
    @forum = Category.create!(name: "Club").forums.create!(name: "Workshop", access_mode: "public")
    @topic = @forum.start_topic(@writer, "Workshop discussion", "First post")
    @post = @topic.posts.sole
    @settings = BoardSetting.current
  end

  test "disabled by default keeps imported thanks private and only an owner can enable the feature" do
    archived = Member.create!(name: "Archive-reader", suspended_at: Time.current)
    ArchiveIdentity.create!(member: archived, status: "active")
    ancient = PostThank.create!(post: @post, member: archived, created_at: 20.days.ago)
    assert_not @settings.post_thanks_enabled?
    sign_in(@reader)
    queries = []
    observer = ->(*arguments) { queries << arguments.last[:sql] }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { get topic_path(@topic) }
    assert_response :success
    assert_select ".post-thanks", count: 0
    assert queries.none? { |sql| sql.include?('FROM "post_thanks"') }
    assert_no_difference "PostThank.count" do
      put post_thank_path(@post)
      assert_response :forbidden
      delete post_thank_path(@post)
      assert_response :forbidden
    end
    get admin_board_settings_path
    assert_response :forbidden
    patch admin_board_settings_path, params: { revision: BoardSetting.current.revision, board_setting: { post_thanks_enabled: "1" } }
    assert_response :forbidden
    delete session_path
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get admin_board_settings_path
    assert_response :success
    assert_select "label.lock-topic", "Permitir que los miembros agradezcan mensajes"
    assert_select "input[type=checkbox][name='board_setting[post_thanks_enabled]'][checked]", count: 0
    patch admin_board_settings_path, params: { revision: BoardSetting.current.revision, board_setting: { post_thanks_enabled: "1" } }
    assert_redirected_to admin_board_settings_path
    assert BoardSetting.current.post_thanks_enabled?
    get topic_path(@topic)
    assert_select ".thanks-count", "1 agradecimiento"
    assert_select ".post-thanks button", "Agradecer"
    assert_not_includes response.body, archived.name

    patch admin_board_settings_path, params: { revision: BoardSetting.current.revision, board_setting: { post_thanks_enabled: "0" } }
    assert_redirected_to admin_board_settings_path
    get topic_path(@topic)
    assert_select ".post-thanks", count: 0
    assert PostThank.exists?(ancient.id)
  end

  test "thank and undo are idempotent and do not bump posts or send alerts" do
    enable
    original = @post.reload.updated_at
    bumped = @topic.reload.updated_at
    sign_in(@reader)
    get topic_path(@topic)
    assert_select ".post-thanks button[aria-label='Thank post 1']", "Thank"
    assert_select ".thanks-count", count: 0
    assert_difference "PostThank.count", 1 do
      assert_no_difference %w[Alert.count AlertMail.count Submission.count Post.count] do
        put post_thank_path(@post)
        assert_redirected_to topic_path(@topic, page: 1, anchor: "post-#{@post.id}")
      end
    end
    assert_equal @reader.id, PostThank.sole.member_id
    assert_equal original, @post.reload.updated_at
    assert_equal bumped, @topic.reload.updated_at
    assert_no_difference "PostThank.count" do
      put post_thank_path(@post)
      assert_response :see_other
    end
    follow_redirect!
    assert_select ".post-thanks button[aria-label='Undo thanks on post 1']", "Undo thanks"
    assert_select ".thanks-count", "1 thank-you"

    visitor = open_session
    visitor.get topic_path(@topic)
    visitor.assert_select ".thanks-count", "1 thank-you"
    visitor.assert_select ".post-thanks form", count: 0
    visitor.put post_thank_path(@post)
    visitor.assert_redirected_to new_session_path
    other = open_session
    other.sign_in(@other)
    other.put post_thank_path(@post)
    other.assert_response :see_other
    get topic_path(@topic)
    assert_select ".thanks-count", "2 thanks"
    assert_difference "PostThank.count", -1 do
      delete post_thank_path(@post)
      assert_response :see_other
    end
    assert_equal @other.id, PostThank.sole.member_id
    assert_no_difference "PostThank.count" do
      delete post_thank_path(@post)
      assert_response :see_other
    end

    author = open_session
    author.sign_in(@writer)
    author.get topic_path(@topic)
    author.assert_select ".thanks-count", "1 thank-you"
    author.assert_select ".post-thanks form", count: 0
    author.put post_thank_path(@post)
    author.assert_response :forbidden
    assert_not PostThank.exists?(post: @post, member: @writer)
  end

  test "member posting restrictions and emergency read-only settings prevent new thanks" do
    enable
    sign_in(@reader)
    BoardSetting.current.update!(review_first_post: true)
    get topic_path(@topic)
    assert_select ".post-thanks", count: 0
    put post_thank_path(@post)
    assert_response :forbidden
    @forum.start_topic(@reader, "Approved contribution", "A normal contribution")
    put post_thank_path(@post)
    assert_response :see_other

    event = ModerationEvent.record!(actor: @owner, forum: @forum, action: :forum_ban,
      target: @post, reason: "Synthetic restriction")
    ban = ForumBan.create!(member: @reader, forum: @forum, moderation_event: event, expires_at: 1.hour.from_now)
    get topic_path(@topic)
    assert_select ".post-thanks button", "Undo thanks"
    put post_thank_path(@post)
    assert_response :forbidden
    delete post_thank_path(@post)
    assert_response :see_other
    assert_empty PostThank.all
    get topic_path(@topic)
    assert_select ".post-thanks form", count: 0
    ban.destroy!

    @topic.update!(locked: true)
    put post_thank_path(@post)
    assert_response :see_other
    BoardSetting.current.update!(read_only: true)
    get topic_path(@topic)
    assert_select ".thanks-count", "1 thank-you"
    assert_select ".post-thanks form", count: 0
    assert_no_difference "PostThank.count" do
      put post_thank_path(@post)
      assert_response :unprocessable_content
      delete post_thank_path(@post)
      assert_response :unprocessable_content
    end
    BoardSetting.current.update!(read_only: false)
    @reader.update!(suspended_at: Time.current)
    put post_thank_path(@post)
    assert_redirected_to new_session_path
    assert_equal 1, PostThank.count
  end

  test "private scopes and currently hidden posts cannot expose or change existing thanks" do
    enable
    private = @forum.category.forums.create!(name: "Private", access_mode: "groups")
    group = Group.create!(name: "Workshop readers")
    group.members << @reader
    grant = private.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, can_reply: true)
    private_topic = private.start_topic(@writer, "Hidden discussion", "Private post")
    private_post = private_topic.posts.sole
    sign_in(@reader)
    put post_thank_path(private_post)
    assert_response :see_other
    outsider = open_session
    outsider.sign_in(@other)
    outsider.get topic_path(private_topic)
    outsider.assert_response :not_found
    outsider.put post_thank_path(private_post)
    outsider.assert_response :not_found
    grant.update!(can_reply: false)
    get topic_path(private_topic)
    assert_select ".post-thanks button", "Undo thanks"
    delete post_thank_path(private_post)
    assert_response :see_other
    grant.update!(can_reply: true)
    put post_thank_path(private_post)
    assert_response :see_other
    grant.destroy!
    get topic_path(private_topic)
    assert_response :not_found
    assert_no_difference "PostThank.count" do
      put post_thank_path(private_post)
      assert_response :not_found
      delete post_thank_path(private_post)
      assert_response :not_found
    end

    put post_thank_path(@post)
    assert_response :see_other
    hidden = PostRemoval.change!(@post.reload, actor: @owner, restore: false,
      revision: PostRemoval.revision(@post), reason: "Review")
    get topic_path(@topic)
    assert_response :not_found
    assert_no_difference "PostThank.count" do
      put post_thank_path(@post)
      assert_response :not_found
      delete post_thank_path(@post)
      assert_response :not_found
    end
    restored = PostRemoval.change!(hidden, actor: @owner, restore: true,
      revision: PostRemoval.revision(hidden), reason: "Reviewed")
    get topic_path(@topic)
    assert_select ".post-thanks button", "Undo thanks"
    assert_select ".thanks-count", "1 thank-you"
    restored.destroy!
    assert_not PostThank.exists?(post_id: @post.id)
    assert PostThank.exists?(post: private_post, member: @reader)
  end

  test "thanks queries stay bounded per page and account closure removes the actor's rows" do
    enable
    posts = [@post, *Array.new(5) { @topic.posts.create!(member: @writer, body: "Another post") }]
    posts.each do |post|
      PostThank.create!(post: post, member: @reader)
      PostThank.create!(post: post, member: @other)
    end
    sign_in(@reader)
    queries = []
    observer = ->(*arguments) { queries << arguments.last[:sql] }
    ActiveSupport::Notifications.subscribed(observer, "sql.active_record") { get topic_path(@topic) }
    assert_response :success
    assert_select ".thanks-count", text: "2 thanks", count: posts.size
    assert_equal 2, queries.count { |sql| sql.include?('FROM "post_thanks"') }
    AccountClosure.reapply!(@reader, confirmation: @reader.name)
    assert_not PostThank.exists?(member: @reader)
    assert_equal posts.size, PostThank.where(member: @other).count
    get topic_path(@topic)
    assert_select ".thanks-count", text: "1 thank-you", count: posts.size
  end

  test "database rejects duplicate and orphan rows and cascades an account deletion" do
    first = PostThank.create!(post: @post, member: @reader)
    assert_database_error(ActiveRecord::RecordNotUnique) do
      PostThank.insert_all!([{ post_id: first.post_id, member_id: first.member_id, created_at: Time.current }])
    end
    assert_database_error(ActiveRecord::InvalidForeignKey) do
      PostThank.insert_all!([{ post_id: -1, member_id: @reader.id, created_at: Time.current }])
    end
    assert_raises(ActiveRecord::RecordInvalid) { PostThank.create!(post: @post, member: @writer) }
    spare = Member.create!(name: "Archive-spare", suspended_at: Time.current)
    PostThank.create!(post: @post, member: spare)
    Member.where(id: spare.id).delete_all
    assert_not PostThank.exists?(member_id: spare.id)
    assert_equal first.id, PostThank.sole.id
  end

  private

  def enable
    BoardSetting.current.update!(post_thanks_enabled: true)
  end
end
