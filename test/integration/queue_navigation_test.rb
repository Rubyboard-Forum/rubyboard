require "test_helper"

class QueueNavigationTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    sign_in @owner
  end

  test "pending applications beyond the first fifty can be reached and reviewed" do
    51.times do |i|
      Member.create!(name: "New#{i}", email_less_status: "pending", password: "A new club member")
    end
    last = Member.pending_registration.order(:id).last
    get registration_settings_path
    assert_select ".pages a[rel=next][href=?]", registration_settings_path(page: 2)
    get registration_settings_path(page: 2)
    assert_select ".row.review", count: 1
    assert_select "form[action=?]", approve_registration_settings_path(last)
    patch approve_registration_settings_path(last), params: { page: 2 }
    assert_redirected_to registration_settings_path(page: 2)
    follow_redirect!
    assert_select ".row.review", count: 50
    assert last.reload.login_allowed?
  end

  test "merge targets are searchable by name and number and stay within the selected forum" do
    forum = Category.create!(name: "Club").forums.create!(name: "Photography")
    other = forum.category.forums.create!(name: "Off topic")
    old = forum.start_topic(@owner, "Film 100%", "First roll")
    other.start_topic(@owner, "Film across the road", "Other forum")
    source = forum.start_topic(@owner, "Film cameras", "Advice")
    21.times { |i| forum.start_topic(@owner, "Equipment #{i}", "Notes") }
    get new_topic_transfer_path(source)
    assert_select "select[name=destination_id] option[value=?]", old.id.to_s, count: 0
    assert_select ".pages a[rel=next]"
    ["film", "100%", "##{old.id}"].each do |query|
      get new_topic_transfer_path(source, destination: query)
      assert_select "select[name=destination_id] option[value=?]", old.id.to_s, text: /Film 100%/
      assert_select "select[name=destination_id] option", count: 2
      assert_not_includes response.body, "Film across the road"
    end
    get new_topic_transfer_path(source, destination: "Nothing matches")
    assert_select "select[name=destination_id]", count: 0
  end
end
