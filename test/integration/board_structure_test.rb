require "test_helper"

class BoardStructureTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @member = create_member(name: "Rider")
    @category = Category.create!(name: "Club")
    @unused = @category.forums.create!(name: "Swap meet")
    @other = Category.create!(name: "Other tracks")
    sign_in @owner
  end

  test "move a whole branch across categories, checking guest access and preserving order and links" do
    @unused.update!(access_mode: "staff")
    parent = @other.forums.create!(name: "Talk")
    sibling = @other.forums.create!(name: "First", parent: parent)
    branch = @category.forums.create!(parent: @unused, name: "Repairs")
    child = @category.forums.create!(parent: branch, name: "Bicycles")
    grandchild = @category.forums.create!(parent: child, name: "Tools")
    topic = child.start_topic(@owner, "Cables", "Keep a spare")
    get edit_forum_path(branch)
    assert_select "#forum_location optgroup[label=?] option[value=?]", @other.name, parent.id.to_s
    assert_select "#forum_location option[value=?]", grandchild.id.to_s, count: 0

    fields = { location: parent.id.to_s, description: "Repair advice" }
    preview = propose(branch, fields)
    assert_select ".access-diff", count: 3
    assert_select "strong", text: "Other tracks › Talk"
    assert_equal @category.id, grandchild.reload.category_id
    assert_equal @unused.id, branch.reload.parent_id
    assert_not ForumAccess.new(nil).allowed?(child, :read)
    assert_not_equal "Repair advice", branch.description

    patch forum_path(branch), params: { forum: fields, confirmation: preview }
    assert_redirected_to branch
    assert_equal [sibling.id, branch.id], parent.children.in_board_order.ids
    assert_equal @other, grandchild.reload.category
    assert_equal [parent, branch, child, grandchild], grandchild.trail
    assert_equal "Repair advice", branch.reload.description
    assert_equal child, topic.reload.forum
    open_session do |guest|
      guest.get topic_path(topic)
      guest.assert_response :success
      guest.assert_select ".trail a[href=?]", forum_path(branch)
    end
  end

  test "moving to the top of a different category requires a current owner confirmation even without guest changes" do
    fields = { location: "category:#{@other.id}" }
    first = propose(@unused, fields)
    assert_select ".access-diff", count: 0
    @unused.forum_grants.create!(audience: "members", can_view: true, can_read: true)
    patch forum_path(@unused), params: { forum: fields, confirmation: first }
    assert_response :conflict
    assert_equal @category, @unused.reload.category
    token = confirmation
    @category.forums.create!(parent: @unused, name: "A new child")
    patch forum_path(@unused), params: { forum: fields, confirmation: token }
    assert_response :conflict
    assert_equal @category, @unused.reload.category
    patch forum_path(@unused), params: { forum: fields, confirmation: confirmation }
    assert_redirected_to @unused
    assert_equal @other, @unused.reload.category
    assert_equal @other, @unused.children.sole.category
  end

  test "a cycle, a missing category or a rejected edit leaves all descendants where they belong" do
    child = @category.forums.create!(parent: @unused, name: "Bike tracks")
    grandchild = @category.forums.create!(parent: child, name: "North")
    [child.id.to_s, grandchild.id.to_s, @unused.id.to_s, "category:999999", "", "2x"].each do |target|
      patch forum_path(@unused), params: { forum: { location: target, name: "Bad move" } }
      assert_response :unprocessable_content
      assert_select ".alert"
    end
    patch forum_path(@unused), params: { forum: { location: "category:#{@other.id}", name: " " } }
    assert_response :unprocessable_content
    assert_equal "Swap meet", @unused.reload.name
    assert_nil @unused.parent_id
    assert_equal @category, child.reload.category
    assert_equal @category, grandchild.reload.category
    assert_equal [@unused, child, grandchild], grandchild.trail
  end

  test "remove an unused starter forum and its empty category with a name check, expiry and separate confirmations" do
    get edit_forum_path(@unused)
    path = admin_forum_removal_path(@unused)
    assert_select "a[href=?]", path
    get path
    assert_response :success
    first = confirmation
    delete path, params: { name: "swap meet", confirmation: first }
    assert_response :unprocessable_content
    @unused.update!(description: "Updated recently")
    delete path, params: { name: @unused.name, confirmation: first }
    assert_response :conflict
    next_token = confirmation
    travel 16.minutes do
      delete path, params: { name: @unused.name, confirmation: next_token }
      assert_response :conflict
    end
    get path
    token = confirmation
    assert_difference "Forum.count", -1 do
      delete path, params: { name: @unused.name, confirmation: token }
      assert_redirected_to administration_path
    end
    follow_redirect!
    path = admin_category_removal_path(@category)
    assert_select "a[href=?]", path
    delete path, params: { name: @category.name, confirmation: token }
    assert_response :conflict
    token = confirmation
    assert_difference "Category.count", -1 do
      delete path, params: { name: @category.name, confirmation: token }
      assert_redirected_to administration_path
    end
  end

  test "the last check protects new discussions, private member data, nested forums and old links" do
    get admin_category_removal_path(@category)
    assert_select "input[name=confirmation]", 0
    assert_no_difference "Forum.count" do
      path = admin_forum_removal_path(@unused)
      get path
      token = confirmation
      draft = Draft.create!(destination: @unused, member: @member, body: "A private draft", subject: "My bicycle",
        version: SecureRandom.hex(16), submission_key: SecureRandom.uuid)
      delete path, params: { name: @unused.name, confirmation: token }
      assert_response :conflict
      assert_select "input[name=confirmation]", 0
      assert_not_includes response.body, "A private draft"
      assert_not_includes response.body, @member.name
      assert_equal @unused, draft.reload.destination
      draft.destroy!
      watch = ForumWatch.create!(forum: @unused, member: @member)
      assert_not_removable path, token
      assert_equal @unused, watch.reload.forum
      watch.destroy!
      old_link = ImportReference.create!(source: "club", kind: "forum", original_id: 42, local_id: @unused.id)
      assert_not_removable path, token
      old_link.destroy!
      @unused.start_topic(@member, "Any parts?", "I need a new tyre.")
      assert_not_removable path, token
    end
    parent = @other.forums.create!(name: "Rain")
    @other.forums.create!(name: "Gear", parent: parent)
    get admin_forum_removal_path(parent)
    assert_select "input[name=confirmation]", 0
  end

  test "a non-owner cannot inspect or confirm removal or move a branch" do
    path = admin_forum_removal_path(@unused)
    get path
    token = confirmation
    other = open_session
    other.get path
    other.assert_redirected_to new_session_path
    other.sign_in @member
    other.get path
    other.assert_response :forbidden
    other.delete path, params: { name: @unused.name, confirmation: token }
    other.assert_response :forbidden
    other.patch forum_path(@unused), params: { forum: { location: "category:#{@other.id}" } }
    other.assert_response :forbidden
    assert_equal @category, @unused.reload.category
  end

  private

  def confirmation
    assert_select "input[name=confirmation]", 1
    css_select("input[name=confirmation]").first["value"]
  end

  def propose(record, fields)
    patch forum_path(record), params: { forum: fields }
    assert_response :success
    confirmation
  end

  def assert_not_removable(path, token)
    delete path, params: { name: @unused.name, confirmation: token }
    assert_response :conflict
    assert_select "input[name=confirmation]", 0
  end
end
