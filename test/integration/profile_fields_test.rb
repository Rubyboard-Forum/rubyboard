require "test_helper"

class ProfileFieldsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Juniper")
    @guest = open_session
    @reader = open_session
    @reader.sign_in create_member(name: "Birch")
    @topic = Category.create!(name: "Club").forums.create!(name: "Walks").start_topic(@writer, "Walk", "Meet at six")
  end

  test "only an administrator can offer fields and delete the answers with confirmation" do
    @guest.get admin_profile_fields_path
    @guest.assert_redirected_to new_session_path
    @reader.get admin_profile_fields_path
    @reader.assert_response :forbidden
    @reader.post admin_profile_fields_path, params: { profile_field: { name: "Shirt size" } }
    @reader.assert_response :forbidden
    assert_empty ProfileField.all

    sign_in @owner
    get admin_profile_fields_path
    assert_select ".acp-menu a[href=?][aria-current]", admin_profile_fields_path
    post admin_profile_fields_path, params: { profile_field: { name: "Camera", hint: "Your favourite", in_posts: "1" } }
    assert_redirected_to admin_profile_fields_path
    field = ProfileField.sole
    assert field.in_posts?
    assert_equal "members", field.audience
    get edit_admin_profile_field_path(field)
    assert_select "input[name=confirm_name][required]"
    post admin_profile_fields_path, params: { profile_field: { name: "camera" } }
    assert_response :unprocessable_content
    assert_equal 1, ProfileField.count
    field.profile_values.create!(member: @writer, body: "Minolta X-700", in_posts: true)
    get admin_profile_fields_path
    assert_includes response.body, "1 answer"
    refute_includes response.body, "Minolta"
    @reader.patch admin_profile_field_path(field), params: { revision: field.lock_version, profile_field: { audience: "public" } }
    @reader.assert_response :forbidden
    @reader.delete admin_profile_field_path(field), params: { revision: field.lock_version, confirm_name: "Camera" }
    @reader.assert_response :forbidden
    delete admin_profile_field_path(field), params: { revision: field.lock_version, confirm_name: "Wrong" }
    assert_equal 1, ProfileValue.count
    delete admin_profile_field_path(field), params: { revision: field.lock_version, confirm_name: "Camera" }
    assert_empty ProfileValue.all
    assert_empty ProfileField.all
  end

  test "members choose separate audiences and one post detail without disclosing their private answers" do
    field = ProfileField.create!(name: "Camera", hint: "Your favourite", audience: "public", in_posts: true)
    second = ProfileField.create!(name: "Discs")
    third = ProfileField.create!(name: "Next build")
    sign_in @writer
    get edit_profile_path
    assert_select "#profile-details input[type=text]", count: 3
    assert_select "#profile-details input[type=checkbox]", count: 1
    assert_select "#profile-details select option[value=public]", count: 1
    save_details(field => ["Canon AE-1", "public", true], second => ["Live at Leeds", "members"],
      third => ["Secret enlarger", "private"])
    assert_redirected_to member_path(@writer)
    get member_path(@writer)
    assert_select ".member-details dd", count: 3
    assert_includes response.body, "Only me"
    assert_not_includes ProfileValue.find_by(profile_field: third).body_before_type_cast, "Secret enlarger"
    @guest.get member_path(@writer)
    @guest.assert_select ".member-details dd", count: 1, text: /Canon AE-1/
    @reader.get member_path(@writer)
    @reader.assert_select ".member-details dd", count: 2
    refute_includes @reader.response.body, "Secret enlarger"
    @guest.get topic_path(@topic)
    @guest.assert_select ".profile-detail", "Camera · Canon AE-1"
    @reader.get topic_path(@topic)
    @reader.assert_select ".profile-detail", count: 1
    refute_includes @reader.response.body, "Live at Leeds"

    get edit_profile_path
    save_details(field => ["Canon AE-1", "members", true], second => ["", "members"], third => ["", "private"])
    assert_equal 1, ProfileValue.count
    @guest.get topic_path(@topic)
    @guest.assert_select ".profile-detail", count: 0
    @reader.get topic_path(@topic)
    @reader.assert_select ".profile-detail", count: 1
    get edit_profile_path
    save_details(field => ["Canon AE-1", "private", true], second => ["", "members"], third => ["", "private"])
    refute ProfileValue.sole.in_posts?
    @reader.get topic_path(@topic)
    @reader.assert_select ".profile-detail", count: 0
    @reader.get member_path(@writer)
    @reader.assert_select ".member-details", count: 0
  end

  test "switching the featured field or reopening public access never re-enables prior sharing" do
    first = ProfileField.create!(name: "Camera", audience: "public", in_posts: true)
    value = first.profile_values.create!(body: "X-700", member: @writer, audience: "public", in_posts: true)
    second = ProfileField.create!(name: "Lens")
    sign_in @owner
    patch admin_profile_field_path(second), params: { revision: second.lock_version, profile_field: { in_posts: "1" } }
    assert_redirected_to admin_profile_fields_path
    assert second.reload.in_posts?
    refute first.reload.in_posts?
    refute value.reload.in_posts?
    patch admin_profile_field_path(first), params: { revision: first.lock_version, profile_field: { in_posts: "1", audience: "members" } }
    assert_redirected_to admin_profile_fields_path
    assert_equal "members", value.reload.audience
    assert first.reload.in_posts?
    refute value.reload.in_posts?
    patch admin_profile_field_path(first), params: { revision: first.lock_version, profile_field: { audience: "public" } }
    assert_equal "public", first.reload.audience
    @guest.get member_path(@writer)
    refute_includes @guest.response.body, "X-700"
    @reader.get member_path(@writer)
    assert_includes @reader.response.body, "X-700"
  end

  test "changed questions, missing fields and stale forms never silently overwrite an answer" do
    field = ProfileField.create!(name: "Camera")
    sign_in @writer
    get edit_profile_path
    revision = form_revision
    field.configure!(name: "Camera brand")
    patch profile_path, params: { member: { signature: "new" }, profile_details: {
      revision: revision, answers: { field.id => { body: "Cosina", audience: "members" } } } }
    assert_response :unprocessable_content
    assert_nil @writer.reload.signature
    assert_empty ProfileValue.all
    assert_includes response.body, "Camera brand"
    save_details(field => ["Cosina", "public"])
    assert_response :unprocessable_content
    assert_empty ProfileValue.all
    save_details(field => ["Cosina", "members"])
    assert_redirected_to member_path(@writer)
    assert_equal "Cosina", ProfileValue.sole.body
    get edit_profile_path
    ProfileValue.sole.update!(body: "Yashica")
    save_details(field => ["Revue", "members"])
    assert_response :unprocessable_content
    assert_equal "Yashica", ProfileValue.sole.body
  end

  test "blocked answers are identified by field name without recording the text" do
    field = ProfileField.create!(name: "Camera")
    SpamSetting.current.update!(enabled: true, phrases: "big sale")
    sign_in @writer
    get edit_profile_path
    save_details(field => ["Big Sale", "members"])
    assert_response :unprocessable_content
    assert_select "#profile-settings [role=alert]", text: /Camera/
    assert_equal 1, SpamActivity.where(surface: "profile_answer", signal: "phrase").sum(:total)
    assert_empty ProfileValue.all
  end

  test "a stale owner form cannot clear another owner's chosen post detail" do
    first = ProfileField.create!(name: "Camera", in_posts: true)
    second = ProfileField.new(name: "Lens")
    second.configure!(in_posts: true)
    assert_raises(ActiveRecord::StaleObjectError) { first.configure!(in_posts: true) }
    assert second.reload.in_posts?
    refute first.reload.in_posts?
  end

  test "invalid answers do not change unrelated profile details" do
    field = ProfileField.create!(name: "Camera")
    sign_in @writer
    ["<b>bad</b>", "multi\nline", "x" * 73].each do |body|
      get edit_profile_path
      patch profile_path, params: { member: { name: "NewName" }, profile_details: {
        revision: form_revision, answers: { field.id => { body: body, audience: "members" } } } }
      assert_response :unprocessable_content
      assert_equal "Juniper", @writer.reload.name
      assert_empty ProfileValue.all
    end
  end

  test "an owner's Spanish controls and member labels work" do
    @owner.update!(locale: "es-ES")
    sign_in @owner
    get admin_profile_fields_path
    assert_select "h1", "Campos del perfil"
    post admin_profile_fields_path, params: { profile_field: { name: "Cámara", hint: "Marca y modelo" } }
    get edit_profile_path
    assert_select "label", text: "Cámara"
    assert_select "option[value=private]", "Solo yo"
  end

  test "the post detail lookup batches all authors on the page" do
    field = ProfileField.create!(name: "Camera", in_posts: true, audience: "public")
    4.times do |index|
      author = create_member(name: "Lens#{index}")
      field.profile_values.create!(member: author, body: "Pentax #{index}", in_posts: true, audience: "public")
      @topic.posts.create!(member: author, body: "My camera #{index}")
    end
    ProfileValue.table_exists?
    assert_queries_match(/FROM "profile_values"/, count: 1) { get topic_path(@topic) }
    assert_select ".profile-detail", count: 4
  end

  test "even private answers belong to the member's archive and go away on closure" do
    field = ProfileField.create!(name: "Camera")
    field.profile_values.create!(body: "Praktica", audience: "private", member: @writer)
    field.profile_values.create!(body: "Pinhole", audience: "private", member: @owner)
    stream = PersonalArchive.new(@writer).build
    Zip::File.open_buffer(stream.read) do |zip|
      info = JSON.parse(zip.read("profile.json"))
      assert_equal([{ "name" => "Camera", "value" => "Praktica", "audience" => "private", "in_posts" => false }],
        info.fetch("profile_fields"))
    end
    AccountClosure.reapply!(@writer, confirmation: @writer.name)
    assert_equal "Pinhole", ProfileValue.sole.body
    get member_path(@writer)
    assert_select ".member-details", count: 0
  ensure
    stream&.close
  end

  private

  def form_revision
    css_select("input[name='profile_details[revision]']").first["value"]
  end

  def save_details(rows)
    answers = rows.to_h do |field, (body, audience, beside)|
      [field.id, { body: body, audience: audience, in_posts: beside ? "1" : "0" }]
    end
    patch profile_path, params: { member: { name: @writer.name }, profile_details: { revision: form_revision, answers: answers } }
  end
end
