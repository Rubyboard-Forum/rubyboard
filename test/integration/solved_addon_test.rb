require "test_helper"

class SolvedAddonTest < ActionDispatch::IntegrationTest
  test "a manifest upload cannot install code and the extension list explains the next step" do
    assert_raises(BoardExtension::Invalid) { BoardExtension.install!(Rails.root.join("addons/solved/manifest.json").read) }
    sign_in(create_member(name: "Host", role: "owner"))
    get admin_extensions_path
    assert_select "#plugins h2", text: "Board features"
    if Rubyboard::Addons["solved"]
      assert_select "#server-addons", /Solved/
    else
      assert_select "#server-addons", /Add solved to RUBYBOARD_ADDONS/
      post admin_extensions_path, params: { addon: "solved" }
      assert_response :not_found
    end
  end

  if Rubyboard::Addons["solved"]
    setup do
      @owner = create_member(name: "Operator", role: "owner")
      @asker = create_member(name: "Robin")
      @helper = create_member(name: "Martin")
      @forum = Category.create!(name: "Darkroom").forums.create!(name: "Help", access_mode: "public")
      @topic = @forum.start_topic(@asker, "Timer issue", "It keeps resetting.")
      @other = @forum.start_topic(@helper, "Stains", "Spots on the film.")
      @reply = @topic.posts.create!(member: @helper, body: "Check the battery")
      @another = @topic.posts.create!(member: @asker, body: "Works now")
    end

    test "activate, choose a forum, change and unmark without changing order" do
      sign_in(@owner)
      post admin_extensions_path, params: { addon: "solved" }
      @addon = BoardExtension.sole
      get addon_solved_forums_path
      assert_response :not_found
      patch admin_extension_path(@addon), params: { active: "1" }
      get edit_admin_extension_path(@addon)
      assert_select "a[href=?]", addon_solved_forums_path
      assert_select "input[name='extension_settings[heading]']", 0
      get addon_solved_forums_path
      assert_response :ok
      get edit_forum_path(@forum)
      assert_select "form[action=?]", addon_solved_forum_path(@forum)
      get topic_path(@topic)
      assert_select ".solved-choose", 0
      patch addon_solved_forum_path(@forum), params: { enabled: "1" }
      assert_redirected_to addon_solved_forums_path(anchor: "forum-#{@forum.id}")
      delete session_path
      sign_in(@asker)
      get topic_path(@topic)
      assert_select ".solved-choose", 2
      ids = @topic.posts.ids
      choose(@reply)
      assert_redirected_to post_path(@reply)
      assert_equal ids, @topic.reload.posts.ids
      get topic_path(@topic)
      assert_select ".solved-link[href=?]", post_path(@reply), text: "Solved in #2"
      assert_select "#post-#{@reply.id} .solved-badge", "Solution"
      choose(@another)
      assert_redirected_to @topic
      assert_equal @reply.id, answer.post_id
      choose(@another, previous: @reply.id)
      assert_redirected_to post_path(@another)
      assert_equal @another.id, answer.post_id
      delete addon_solved_answer_path(@topic), params: { previous: @another.id }
      assert_redirected_to post_path(@another)
      assert_nil answer
    end

    test "guest filters on title lists, then loses access when the forum becomes private" do
      enable
      sign_in(@asker)
      choose(@reply)
      visitor = open_session
      visitor.get forum_path(@forum, addon_solved: "answered")
      visitor.assert_select ".solved-badge[href=?]", post_path(@reply)
      visitor.assert_select ".row .subject", count: 1
      visitor.get forum_path(@forum, addon_solved: "open")
      visitor.assert_select ".row .subject", count: 1, text: /Stains/
      visitor.get topic_path(@topic)
      visitor.assert_select ".solved-link", count: 1
      visitor.assert_select ".solved-choose", count: 0
      @forum.update!(access_mode: "staff")
      visitor.get topic_path(@topic)
      visitor.assert_response :not_found
      visitor.get post_path(@reply)
      visitor.assert_response :not_found
      assert_empty Solved::Answers.new(@addon).visible(@asker)
    end

    test "a forum moderator can choose on a closed topic but another member cannot" do
      enable
      sign_in(@helper)
      choose(@reply)
      assert_response :forbidden
      patch addon_solved_forum_path(@forum), params: { enabled: "0" }
      assert_response :forbidden
      @topic.update!(locked: true)
      group = Group.create!(name: "Guides", color: "#216834")
      group.memberships.create!(member: @helper)
      @forum.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true, can_moderate: true)
      choose(@topic.posts.first)
      assert_response :forbidden
      choose(@other.posts.first)
      assert_response :not_found
      choose(@reply)
      assert_redirected_to post_path(@reply)
      @forum.forum_grants.destroy_all
      delete addon_solved_answer_path(@topic), params: { previous: @reply.id }
      assert_response :forbidden
      assert_equal @reply.id, answer.post_id
    end

    test "switching off removes routes, styles, and buttons, and hidden replies stay cleared" do
      enable
      sign_in(@asker)
      choose(@reply)
      @addon.switch!(false)
      choose(@another)
      assert_response :not_found
      get topic_path(@topic)
      assert_select ".solved-link, .solved-choose, link[href*='solved/style']", count: 0
      PostRemoval.change!(@reply, actor: @owner, reason: "Wrong date", revision: PostRemoval.revision(@reply), restore: false)
      assert_nil answer
      @addon.switch!(true)
      hidden = Post.removed.find(@reply.id)
      PostRemoval.change!(hidden, actor: @owner, reason: "Corrected", revision: PostRemoval.revision(hidden), restore: true)
      get topic_path(@topic)
      assert_select ".solved-link", 0
      assert_select ".solved-choose", 2
    end

    test "moving the answer or its topic removes the marker even if the plugin is inactive" do
      enable
      sign_in(@asker)
      choose(@another)
      fields = { operation: "split", revision: TopicTransfer.revision(@topic), reason: "Related issue",
        title: "Accessories", post_id: @another.id }
      TopicTransfer.new(@owner, @topic, fields).apply!
      assert_nil answer
      choose(@reply)
      assert_equal @reply.id, answer.post_id
      @addon.switch!(false)
      @topic.reload.update!(forum: @forum.category.forums.create!(name: "Other"))
      assert_nil answer
      @addon.remove!
      assert_empty AddonLink.all
    end

    test "forum opt-out and read-only mode are enforced again on submit" do
      enable
      sign_in(@asker)
      Solved::Answers.new(@addon).configure!(@forum, @owner, false)
      choose(@reply)
      assert_response :not_found
      Solved::Answers.new(@addon).configure!(@forum, @owner, true)
      BoardSetting.current.update!(read_only: true)
      choose(@reply)
      assert_response :forbidden
      assert_nil answer
    end

    private

    def enable
      @addon = BoardExtension.install_addon!("solved")
      @addon.switch!(true)
      Solved::Answers.new(@addon).configure!(@forum, @owner, true)
    end

    def choose(reply, previous: "")
      put addon_solved_answer_path(@topic), params: { post_id: reply.id, previous: previous }
    end

    def answer = @addon.addon_links.find_by(name: "answer", topic: @topic)
  end
end
