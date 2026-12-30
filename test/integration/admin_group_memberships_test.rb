require "test_helper"

class AdminGroupMembershipsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "organiser", role: "owner")
    @group = Group.create!(name: "Dawn crew")
    @other = Group.create!(name: "Evening shift")
  end

  test "search matches literal names in the current group, including inactive members" do
    sign_in(@owner)
    member = add_member("River_side")
    add_member("Riverside")
    add_member("Other")
    member.update!(suspended_at: Time.current)
    @other.memberships.create!(member: create_member(name: "Another_side"))

    get edit_admin_group_path(@group, q: " _SiDe ")
    assert_response :success
    assert_select "h2.bar", text: "Members (3)"
    assert_select "#group-filter[value=?]", "_SiDe"
    assert_select ".acp-group", count: 1 do
      assert_select "strong a", text: "River_side"
      assert_select "a[href=?]", admin_preview_path(member_name: member.name), count: 0
      assert_select "button[aria-label=?]", "Remove River_side"
    end
    assert_includes response.body, "1 match"
    assert_includes response.body, "Inactive"
    assert_select "a[href=?]", edit_admin_group_path(@group), text: "Clear search"
    get edit_admin_group_path(@group, q: "%")
    assert_select ".acp-group", count: 0
    assert_includes response.body, "No members in this group match that name."
    get edit_admin_group_path(@group, q: member.email)
    assert_select ".acp-group", count: 0
  end

  test "membership list is ordered, bounded, and paged without losing the filter" do
    sign_in(@owner)
    populate
    loaded = 0
    count = lambda do |*args|
      event = args.last
      loaded += event.fetch(:record_count) if event[:class_name] == "Membership"
    end
    ActiveSupport::Notifications.subscribed(count, "instantiation.active_record") do
      get edit_admin_group_path(@group, q: "CrEw")
    end
    assert_response :success
    assert_equal 20, loaded
    assert_select "h2.bar", text: "Members (22)"
    assert_includes response.body, "21 matches"
    assert_equal (1..20).map { |n| crew_name(n) }, css_select(".acp-group strong a").map(&:text)
    assert_select ".acp-remove", count: 20
    assert_select ".pages a[rel=next][href=?]", edit_admin_group_path(@group, q: "CrEw", page: 2)
    assert_select ".page-jump input[type=hidden][name=q][value=?]", "CrEw"
    assert_select "a[href='#group-settings']"
    assert_select "form[role=search] #group-filter"
    assert_select "form[role=search] input[name=page]", count: 0

    get edit_admin_group_path(@group, q: "CrEw", page: 900)
    assert_select ".pages strong[aria-current=page]", text: "2"
    assert_select ".acp-group strong a", text: crew_name(21), count: 1
    assert_select ".acp-remove", count: 1
    assert_select "form[action=?]", admin_group_membership_path(@group, @last, q: "CrEw", page: 2)
    assert_select "form[action=?]", admin_group_memberships_path(@group, q: "CrEw", page: 2)
    assert_select "#group-settings form[action=?]", admin_group_path(@group, q: "CrEw", page: 2)
  end

  test "adding, failed edits and removing the final match redirect within the filtered group" do
    sign_in(@owner)
    populate
    filter = { q: "crew", page: 2 }
    back = edit_admin_group_path(@group, filter)
    person = create_member(name: "Fresh")
    post admin_group_memberships_path(@group, filter), params: { member_name: person.name }
    assert_redirected_to back
    assert @group.memberships.exists?(member: person)
    assert_no_difference "Membership.count" do
      [person.name, "Missing"].each do |name|
        post admin_group_memberships_path(@group, filter), params: { member_name: name }
        assert_redirected_to back
        assert flash[:alert]
      end
    end
    patch admin_group_path(@group, filter), params: { group: { color: "red" } }
    assert_response :unprocessable_content
    assert_select "#group-filter[value=crew]"
    assert_select ".pages strong[aria-current=page]", text: "2"
    patch admin_group_path(@group, filter), params: { group: { badge: "early" } }
    assert_redirected_to back
    delete admin_group_path(@group, filter), params: { confirm_name: "wrong" }
    assert_redirected_to back
    delete admin_group_membership_path(@other, @last, filter)
    assert_response :not_found
    delete admin_group_membership_path(@group, @last, filter)
    assert_redirected_to edit_admin_group_path(@group, q: "crew")
    follow_redirect!
    assert_select ".acp-group", count: 20
    assert_select ".pages", count: 0
    assert_select "h2.bar", text: "Members (22)"
    assert_includes response.body, "20 matches"
  end

  test "Spanish owners see localized controls, counts and removal feedback" do
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get edit_admin_group_path(@group)
    assert_includes response.body, "Este grupo aún no tiene miembros."
    person = add_member("Luna")
    get edit_admin_group_path(@group, q: "una")
    assert_select "h2.bar", text: "Miembros (1)"
    assert_select "label[for=group-filter]", text: "Buscar un miembro en este grupo"
    assert_select ".acp-remove[aria-label=?]", "Quitar a Luna"
    assert_includes response.body, "1 coincidencia"
    delete admin_group_membership_path(@group, @group.memberships.sole, q: "una")
    assert_equal "Se ha quitado a #{person.name} del grupo #{@group.name}.", flash[:notice]
    follow_redirect!
    assert_select "h2.bar", text: "Miembros (0)"
    assert_includes response.body, "No hay miembros de este grupo con ese nombre."
    assert_select "a[href=?]", edit_admin_group_path(@group), text: "Borrar búsqueda"
  end

  private

  def add_member(name)
    member = create_member(name: name)
    @group.memberships.create!(member: member)
    member
  end

  def crew_name(number)
    format(number.even? ? "crew%02d" : "Crew%02d", number)
  end

  def populate
    member = add_member(crew_name(21))
    @last = @group.memberships.find_by!(member: member)
    20.downto(1) { |index| add_member(crew_name(index)) }
    add_member("Unaffiliated")
  end
end
