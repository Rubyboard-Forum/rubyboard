require "test_helper"

class AdministrationTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "organiser", role: "owner")
    @category = Category.create!(name: "Arcade")
    @first = @category.forums.create!(name: "First")
    @second = @category.forums.create!(name: "Second")
  end

  test "only an owner may inspect or change the board structure" do
    get administration_path
    assert_redirected_to new_session_path
    sign_in(create_member)
    get administration_path
    assert_response :forbidden
    get root_path
    assert_select "a[href=?]", administration_path, count: 0
    assert_no_difference ["Category.count", "Forum.count"] do
      post admin_categories_path, params: { category: { name: "Rejected" } }
      assert_response :forbidden
      post admin_forums_path(@category), params: { forum: { name: "Rejected" } }
      assert_response :forbidden
    end
    patch admin_category_path(@category), params: { category: { name: "Changed" } }
    assert_response :forbidden
    patch move_category_path(@category), params: { direction: "up" }
    assert_response :forbidden
    patch move_forum_path(@first), params: { direction: "down" }
    assert_response :forbidden
    assert_equal "Arcade", @category.reload.name
    assert_nil @first.reload.position
  end

  test "owner can build and rename a category without injecting structural fields" do
    sign_in(@owner)
    get administration_path
    assert_response :success
    assert_select "h1", "Administration"
    assert_select "button[aria-label='Move First up'][disabled]"
    assert_difference "Category.count" do
      post admin_categories_path, params: { category: { name: "  Console ", position: -9 } }
      assert_response :see_other
    end
    category = Category.find_by!(name: "Console")
    assert_nil category.position
    patch admin_category_path(category), params: { category: { name: "Games" } }
    assert_equal "Games", category.reload.name
    post admin_forums_path(category), params: { forum: { name: "Retro", description: "1990s",
      category_id: @category.id, parent_id: @first.id, position: -1 } }
    assert_response :see_other
    forum = category.forums.sole
    assert_nil forum.parent_id
    assert_nil forum.position
    assert_equal "Retro", forum.name
    patch move_category_path(category), params: { direction: "up" }
    assert_response :see_other
    get root_path
    assert_equal %w[Games Arcade], css_select("summary.bar strong").map(&:text).select { |n| %w[Games Arcade].include?(n) }
  end

  test "moves respect sibling boundaries and leave permalinks intact" do
    sign_in(@owner)
    child = @category.forums.create!(name: "Child", parent: @first)
    sibling = @category.forums.create!(name: "Other", parent: @first)
    topic = child.start_topic(@owner, "Reading", "Hello")
    patch move_forum_path(sibling), params: { direction: "up" }
    patch move_forum_path(@first), params: { direction: "down" }
    patch move_forum_path(@first), params: { direction: "down" }
    patch move_forum_path(@first), params: { direction: "sideways" }
    assert_response :unprocessable_content
    third = @category.forums.create!(name: "Third")
    tree = ForumTree.new(nil)
    assert_equal [@second, @first, third], tree.roots(@category)
    assert_equal [sibling, child], tree.children(@first)
    assert_equal @first, child.reload.parent
    get post_path(topic.posts.first)
    assert_response :redirect
    assert_includes response.location, "/topics/#{topic.id}?page=1#post-"
    child.update!(parent: nil)
    assert_equal 3, child.position
    assert_equal child, ForumTree.new(nil).roots(@category).last
  end

  test "failed edits preserve the existing data and show the form" do
    sign_in(@owner)
    patch admin_category_path(@category), params: { category: { name: " " } }
    assert_response :unprocessable_content
    assert_equal "Arcade", @category.reload.name
    assert_select "#edit_category_#{@category.id}[open]" do
      assert_select "[role=alert]", count: 1
      assert_select "form[action=?]", admin_category_path(@category, anchor: "edit_category_#{@category.id}")
      assert_select "input[name='category[name]']"
    end
    assert_no_difference "Forum.count" do
      post admin_forums_path(@category), params: { forum: { name: "B" * 81 } }
      assert_response :unprocessable_content
      assert_select "#new_forum_category_#{@category.id}[open]" do
        assert_select "[role=alert]", count: 1
        assert_select "input[name='forum[name]'][value=?]", "B" * 81
      end
    end
  end

  test "submitted access mode errors keep the creation form open without defaulting to public" do
    sign_in(@owner)
    assert_no_difference "Forum.count" do
      post admin_forums_path(@category), params: { forum: { name: "Private chat", access_mode: ["groups"] } }
    end
    assert_response :unprocessable_content
    assert_select "#new_forum_category_#{@category.id}[open]" do
      assert_select "input[name='forum[name]'][value='Private chat']"
      assert_select "select[name='forum[access_mode]'][required] option[value='']", "Choose access"
      assert_select "option[value=inherit][selected]", count: 0
    end
  end

  test "the localized structure page links to the category form and provides nearby forum actions" do
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get administration_path
    assert_select "h1", "Administración"
    assert_select ".board-admin a[href='#new-category']", "Nueva categoría"
    assert_select ".admin-tools summary", "Nuevo foro"
    assert_select ".admin-tools + .admin-forum a[href=?]", edit_admin_permission_path(@first), text: "Acceso"
    assert_select "#new-category input[value='Crear categoría']"
    assert_select ".translation_missing", count: 0
    post admin_categories_path, params: { category: { name: " " } }
    assert_response :unprocessable_content
    assert_select "#new-category [role=alert]", "El nombre de la categoría no puede estar vacío"
  end
end
