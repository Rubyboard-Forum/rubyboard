require "test_helper"

class PersonalPhotosTest < ActionDispatch::IntegrationTest
  setup do
    @painter = create_member(name: "Painter")
    @owner = create_member(name: "Owner", role: "owner")
    @studio = Category.create!(name: "Art").forums.create!(name: "Studio")
    @topic = @studio.start_topic(@painter, "Seaside", "A day by the shore")
    @post = @topic.posts.first
    @photo = attach(@post, "Fishing boats", 30)
    @url = post_image_path(@post, @photo)
    @edit = edit_post_image_path(@post, @photo)
    sign_in @painter
  end

  test "only my own accessible photos appear, even if a member id is supplied" do
    other = @topic.posts.create!(member: @owner, body: "A nice day")
    attach(other, "Not mine", 123)
    hidden = @topic.posts.create!(member: @painter, body: "Not available")
    attach(hidden, "Sensitive title", 13)
    PostRemoval.change!(hidden, actor: @owner, revision: PostRemoval.revision(hidden), restore: false, reason: "Owner review")

    visitor = open_session
    visitor.get personal_photos_path
    visitor.assert_redirected_to new_session_path
    visitor.get member_path(@painter)
    visitor.assert_select ".profile-actions a[href=?]", personal_photos_path, 0
    get edit_profile_path
    assert_select ".profile-space a[href=?]", personal_photos_path
    get member_path(@painter)
    assert_select ".profile-actions a[href=?]", personal_photos_path
    get personal_photos_path(member_id: @owner.id)
    assert_response :success
    assert_select ".photo-item", count: 1
    assert_select ".photo-item img[alt=?]", @photo.alt_text
    assert_select ".photo-item a[href=?]", post_path(@post)
    assert_select "meter[value='43']"
    assert_not_includes response.body, "Not mine"
    assert_not_includes response.body, "Sensitive title"

    @topic.update!(forum: @studio.category.forums.create!(name: "Hidden", access_mode: "staff"))
    get personal_photos_path
    assert_response :success
    assert_select ".photo-item", count: 0
    assert_not_includes response.body, @photo.alt_text
    get @edit
    assert_response :not_found
    patch @url, params: edit_params
    assert_response :not_found
  end

  test "newest and largest work across pages without forcing images on" do
    12.times do |i|
      entry = @topic.posts.create!(member: @painter, body: "Exhibit #{i}")
      attach(entry, "Crane #{i}", 3 + i)
    end
    @painter.update!(show_images: false, locale: "es-ES")
    get personal_photos_path
    assert_response :success
    assert_select "h1", text: /Mis fotos/
    assert_select ".photo-item img", 0
    assert_select ".photo-item", 12
    assert_select ".photo-item a", text: "Crane 11"
    assert_not_includes response.body, @photo.alt_text
    get personal_photos_path(sort: "largest")
    assert_response :success
    assert_includes css_select(".photo-item").first.text, "Fishing boats"
    assert_select "a[rel=next][href=?]", personal_photos_path(page: 2, sort: "largest")
    get personal_photos_path(page: 8, sort: "largest")
    assert_select ".photo-item", 1
    assert_includes css_select(".photo-item").first.text, "Crane 0"
    assert_select "a[rel=prev][href=?]", personal_photos_path(page: 1, sort: "largest")
  end

  test "attaching a photo to an existing post checks the description against the forum rules" do
    SpamSetting.current.update!(phrases: "bad phrase")
    assert_no_difference "PostImage.count" do
      post post_images_path(@post), params: {
        image: file_fixture_upload("landscape.png", "image/png"), alt_text: "the bad phrase"
      }
    end
    assert_response :unprocessable_content
    assert_select "details[open] input[name=alt_text][value=?]", "the bad phrase"
  end

  test "edit a description and keep the original bytes and photo link" do
    before = @photo.jpeg
    get @edit, params: { from: "photos", sort: "largest", page: "1" }
    assert_response :success
    assert_select "input[name=alt_text][value=?]", @photo.alt_text
    assert_select "input[name=version][value=?]", @photo.description_version
    assert_select "details.photo-remove form[action=?]", @url
    patch @url, params: edit_params.merge(from: "photos", sort: "largest", page: 1,
      member_id: @owner.id, jpeg: "Other", download_count: 77)
    assert_redirected_to personal_photos_path(sort: "largest", anchor: "post_image_#{@photo.id}")
    assert_equal 'At the <pier> "East"', @photo.reload.alt_text
    assert_equal @painter, @photo.member
    assert_equal 0, @photo.download_count
    assert_equal before, @photo.jpeg
    follow_redirect!
    assert_select ".photo-item a", text: @photo.alt_text
    get topic_path(@topic)
    assert_select "figure img[alt=?]", @photo.alt_text
    assert_select "a[href=?]", @edit
    assert_select "details.photo-remove input[name=version][value=?]", @photo.description_version
    assert_difference "PostImage.count", -1 do
      delete @url, params: { from: "photos", sort: "largest", page: 2, version: @photo.description_version }
    end
    assert_redirected_to personal_photos_path(sort: "largest", page: 2)
  end

  test "stale or invalid descriptions cannot overwrite a change or remove the photo" do
    old = @photo.description_version
    @photo.update!(alt_text: "Sunset", updated_at: 1.second.from_now)
    patch @url, params: edit_params.merge(version: old)
    assert_response :conflict
    assert_select ".alert", text: /Sunset/
    assert_select "form input[name=alt_text][value=?]", edit_params[:alt_text]
    assert_select "form input[name=version][value=?]", @photo.description_version
    delete @url, params: { version: old }
    assert_response :see_other
    assert_equal "Sunset", @photo.reload.alt_text
    SpamSetting.current.update!(phrases: "bad phrase")
    ["", "a" * 251, "two\nlines", ["bad"], "the bad phrase"].each do |bad|
      patch @url, params: edit_params.merge(alt_text: bad)
      assert_response :unprocessable_content
      assert_equal "Sunset", @photo.reload.alt_text
    end
  end

  test "edit time, lock, author ownership and board pause are enforced before changing a description" do
    staff = open_session
    staff.sign_in @owner
    staff.get @edit
    staff.assert_response :forbidden
    staff.patch @url, params: edit_params
    staff.assert_response :forbidden
    @topic.update!(locked: true)
    assert_view_only :forbidden
    @topic.update!(locked: false)
    @post.update!(created_at: 2.days.ago)
    assert_view_only :forbidden
    @post.update!(created_at: Time.current)
    BoardSetting.current.update!(read_only: true)
    assert_view_only :unprocessable_content
    assert_equal "Fishing boats", @photo.reload.alt_text
  end

  private

  def attach(entry, description, bytes)
    PostImage.create!(post: entry, member: entry.member, alt_text: description, jpeg: ("x" * bytes).b)
  end

  def edit_params
    { version: @photo.description_version, alt_text: 'At the <pier> "East"' }
  end

  def assert_view_only(status)
    get personal_photos_path
    assert_response :success
    assert_select ".photo-item a[href=?]", post_path(@post)
    assert_select ".photo-item a[href*='/edit']", 0
    get @edit
    assert_response status
    patch @url, params: edit_params
    assert_response status
  end
end
