require "test_helper"

class AvatarsTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Ewan", avatar: "blue")
    @other = create_member(name: "Alex")
  end

  test "only signed in members can manage their own photo" do
    get edit_avatar_path
    assert_redirected_to new_session_path
    upload
    assert_redirected_to new_session_path
    delete avatar_path
    assert_redirected_to new_session_path
    assert_empty Avatar.all

    sign_in(@owner)
    get edit_avatar_path
    assert_response :success
    assert_select "form[enctype='multipart/form-data'] input[type=file][name=avatar_upload]"
    assert_select ".avatar-preview .pixel.blue"
    upload(member_id: @other.id, avatar_version: "chosen")
    assert_redirected_to edit_avatar_path
    assert_equal @owner.id, Avatar.sole.member_id
    assert_nil @other.reload.avatar_version
    assert_match(/\A[0-9a-f]{24}\z/, @owner.reload.avatar_version)
    assert_equal "blue", @owner.avatar

    assert_no_queries_match(/FROM "avatars"/) do
      get edit_avatar_path
      assert_response :success
      assert_select ".avatar-preview img.member-photo[src=?]", photo_path
    end

    delete session_path
    sign_in(@other)
    delete avatar_path, params: { member_id: @owner.id }
    assert_equal @owner.id, Avatar.sole.member_id
  end

  test "a guest gets only the current converted JPEG for an active account" do
    sign_in(@owner)
    upload
    @owner.reload
    original = photo_path
    delete session_path
    get original
    assert_response :success
    assert_equal "image/jpeg", response.media_type
    assert_match(/inline/, response.headers["Content-Disposition"])
    assert_match(/no-store/, response.headers["Cache-Control"])
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
    assert_equal "same-origin", response.headers["Cross-Origin-Resource-Policy"]
    assert response.body.b.start_with?("\xff\xd8\xff".b)
    assert_equal Avatar.sole.jpeg_data, response.body.b

    get member_avatar_path(@other, version: @owner.avatar_version)
    assert_response :not_found
    @owner.update!(suspended_at: Time.current)
    get original
    assert_response :not_found
    @owner.update!(suspended_at: nil, verified_at: nil)
    get original
    assert_response :not_found
  end

  test "replacement rotates the URL and removal brings back the classic choice" do
    sign_in(@owner)
    upload
    @owner.reload
    original = photo_path
    assert_no_difference "Avatar.count" do
      upload
      assert_redirected_to edit_avatar_path
    end
    @owner.reload
    current = photo_path
    refute_equal original, current
    get original
    assert_response :not_found
    get current
    assert_response :success
    assert_difference "Avatar.count", -1 do
      delete avatar_path
      assert_redirected_to edit_avatar_path
    end
    assert_nil @owner.reload.avatar_version
    get current
    assert_response :not_found
    get edit_avatar_path
    assert_select ".avatar-preview .pixel.blue"
  end

  test "invalid uploads leave the previous version intact" do
    sign_in(@owner)
    upload
    version = @owner.reload.avatar_version
    jpeg = Avatar.sole.jpeg_data
    fake = Rack::Test::UploadedFile.new(StringIO.new("not a picture"), "image/png", true, original_filename: "photo.png")
    [fake, "fake.png", nil].each do |bad_file|
      patch avatar_path, params: { avatar_upload: bad_file }
      assert_response :unprocessable_content
      assert_equal version, @owner.reload.avatar_version
      assert_equal jpeg, Avatar.sole.jpeg_data
    end
    Avatar.sole.update_column(:jpeg_data, "unreadable")
    get photo_path
    assert_response :not_found
  end

  test "a read-only board pauses uploads but allows removal" do
    sign_in(@owner)
    upload
    version = @owner.reload.avatar_version
    BoardSetting.current.update!(read_only: true)
    get edit_avatar_path
    assert_select "input[type=file]", count: 0
    upload
    assert_response :unprocessable_content
    assert_equal version, @owner.reload.avatar_version
    delete avatar_path
    assert_empty Avatar.all
    assert_nil @owner.reload.avatar_version
  end

  private

  def upload(**extra)
    patch avatar_path, params: { avatar_upload: fixture_file_upload("landscape.png", "image/png") }.merge(extra)
  end

  def photo_path
    member_avatar_path(@owner, version: @owner.avatar_version)
  end
end
