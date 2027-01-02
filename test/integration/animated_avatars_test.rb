require "test_helper"

class AnimatedAvatarsTest < ActionDispatch::IntegrationTest
  setup do
    @member = create_member(name: "Moss")
    sign_in(@member)
  end

  test "an ordinary GIF upload serves a new WebP and a square first frame" do
    upload(gif)
    assert_redirected_to edit_avatar_path
    photo = Avatar.sole
    assert_equal [128, 128], BoardImage.jpeg_size(photo.jpeg_data)
    frames = AvatarFrames.read(photo.animation_data)
    assert_equal [2, 1, 2], [frames.width, frames.height, frames.count]
    assert_equal [80, 90], delays(photo.animation_data)
    refute_includes photo.animation_data, "private"
    refute_includes photo.jpeg_data, "private"
    assert_match(/\A[0-9a-f]{24}\z/, @member.reload.avatar_version)
    still, motion = urls

    assert_no_queries_match(/FROM "avatars"/) do
      get edit_avatar_path
      assert_select ".avatar-preview picture.pixel" do
        assert_select "source[type='image/webp'][media='(prefers-reduced-motion: no-preference)'][srcset=?]", motion
        assert_select "img.member-photo[src=?][alt='']", still
      end
      assert_select "input[name=avatar_upload][accept='image/jpeg,image/png,image/gif,image/webp']"
    end

    delete session_path
    get still
    assert_equal "image/jpeg", response.media_type
    assert_equal photo.jpeg_data, response.body.b
    get motion
    assert_equal "image/webp", response.media_type
    assert_equal photo.animation_data, response.body.b
    assert_equal "nosniff", response.headers["X-Content-Type-Options"]
    assert_equal "same-origin", response.headers["Cross-Origin-Resource-Policy"]
    assert_includes response.headers["Cache-Control"], "no-store"
    assert_includes response.headers["Content-Disposition"], "avatar.webp"

    stranger = create_member(name: "Peer")
    get member_avatar_path(stranger, version: @member.avatar_version, motion: 1)
    assert_response :not_found
    @member.update!(suspended_at: Time.current)
    get motion
    assert_response :not_found
    @member.update!(suspended_at: nil, verified_at: nil)
    get motion
    assert_response :not_found
  end

  test "WebP metadata is discarded and the personal archive contains both derivatives" do
    upload(gif(width: 256, height: 128))
    assert_redirected_to edit_avatar_path
    input = with_xmp(Avatar.sole.animation_data)
    upload(input)
    assert_redirected_to edit_avatar_path
    photo = Avatar.sole
    frames = AvatarFrames.read(photo.animation_data)
    assert_equal [128, 64, 2], [frames.width, frames.height, frames.count]
    refute frames.metadata?
    assert_includes input, "private"
    refute_includes photo.animation_data, "private"
    assert_equal [80, 90], delays(photo.animation_data)
    assert_equal photo.animation_data.bytesize + photo.jpeg_data.bytesize, BoardUsage.new.avatars

    post personal_export_path, params: { current_password: "correct horse battery staple" }
    assert_response :success
    Zip::File.open_buffer(StringIO.new(response.body.b)) do |zip|
      assert_equal photo.jpeg_data, zip.read("avatar.jpg").b
      assert_equal photo.animation_data, zip.read("avatar.webp").b
    end
  end

  test "a still replaces the animation and all older versions stop working" do
    upload(gif)
    old = urls
    patch avatar_path, params: { avatar_upload: fixture_file_upload("landscape.png", "image/png") }
    assert_redirected_to edit_avatar_path
    assert_nil Avatar.sole.animation_data
    old.each { |url| get url; assert_response :not_found }
    urls.each do |url|
      get url
      assert_response :success
      assert_equal "image/jpeg", response.media_type
    end
    upload(gif(frames: 1))
    assert_redirected_to edit_avatar_path
    assert_nil Avatar.sole.animation_data
    upload(gif)
    current = urls
    delete avatar_path
    assert_empty Avatar.all
    current.each { |url| get url; assert_response :not_found }
    upload(gif)
    current = urls
    AccountClosure.reapply!(@member, confirmation: @member.name)
    assert_empty Avatar.all
    current.each { |url| get url; assert_response :not_found }
  end

  test "a failed replacement keeps the old version and both files" do
    upload(gif)
    version = @member.reload.avatar_version
    saved = Avatar.sole
    webp = saved.animation_data
    [gif.chop, gif + "tail", gif(frames: 121), gif(width: 4000, height: 3000),
      webp.chop, webp + "tail", "GIF89a".b + "x" * BoardImage::MAX_BYTES].each do |bad|
      upload(bad)
      assert_response :unprocessable_content
      assert_equal version, @member.reload.avatar_version
      assert_equal saved.jpeg_data, Avatar.sole.jpeg_data
      assert_equal saved.animation_data, Avatar.sole.animation_data
    end
    Avatar.sole.update_column(:animation_data, "broken")
    get urls.last
    assert_response :not_found
  end

  test "the board budget includes animation and only charges the difference for replacements" do
    old_limit = ENV["RUBYBOARD_MEDIA_MIB"]
    ENV["RUBYBOARD_MEDIA_MIB"] = "1"
    upload(gif)
    size = MediaBudget.used
    photo = Avatar.sole
    other = create_member(name: "Peer")
    Avatar.create!(member: other, jpeg_data: "a" * (1.megabyte - size))
    assert_equal 1.megabyte, MediaBudget.used
    upload(gif)
    assert_redirected_to edit_avatar_path
    delete avatar_path
    assert_equal 1.megabyte - size, MediaBudget.used
    Avatar.sole.update_column(:jpeg_data, "a" * (1.megabyte - photo.jpeg_data.bytesize))
    upload(gif)
    assert_response :unprocessable_content
    refute Avatar.exists?(member: @member)
  ensure
    ENV["RUBYBOARD_MEDIA_MIB"] = old_limit
  end

  test "frame bounds, nested image dimensions and truncation are checked before decoding" do
    upload(gif)
    webp = Avatar.sole.animation_data
    frame = webp.index("ANMF") + 8
    first = webp.index("VP8L") + 8
    [gif(width: 1), gif(width: 8193), gif(height: 0), gif(frames: 0),
      webp.dup.tap { |s| s.setbyte(frame, 2) },
      webp.dup.tap { |s| s.setbyte(frame + 6, 3) },
      webp.dup.tap { |s| s.setbyte(first + 1, 255) },
      webp.dup.tap { |s| s[frame - 4, 4] = [webp.size].pack("V") }].each do |bad|
      assert_raises(BoardImage::Invalid) { AvatarFrames.read(bad) }
    end
    [gif, webp].each do |image|
      12.upto(image.size - 1) do |length|
        part = image.byteslice(0, length)
        part[4, 4] = [length - 8].pack("V") if part.start_with?("RIFF")
        # A complete one-frame animation can end at an ANMF boundary.
        next if part.end_with?("\0") && image == webp && length == webp.rindex("ANMF")
        assert_raises(BoardImage::Invalid) { AvatarFrames.read(part) }
      end
    end
  end

  private

  def upload(bytes)
    # A misleading MIME type and filename must never choose the image loader.
    file = Rack::Test::UploadedFile.new(StringIO.new(bytes), "image/png", true, original_filename: "avatar.png")
    patch avatar_path, params: { avatar_upload: file }
  end

  def urls
    version = @member.reload.avatar_version
    [member_avatar_path(@member, version: version), member_avatar_path(@member, version: version, motion: 1)]
  end

  # A red and blue pair of 2x1 frames with independent delays and a private comment.
  def gif(frames: 2, width: 2, height: 1)
    data = "GIF89a".b + [width, height, 0x80, 0, 0].pack("vvCCC")
    data << "\xff\x00\x00\x00\x00\xff".b
    data << "\x21\xff\x0bNETSCAPE2.0\x03\x01\0\0\0".b
    data << "\x21\xfe\x07private\x00".b
    frames.times do |index|
      data << "\x21\xf9\x04\x00".b << [8 + index, 0, 0].pack("vCC")
      data << "\x2c".b << [0, 0, 2, 1, 0].pack("vvvvC")
      data << [2, 2, index.even? ? 4 : 76, 10, 0].pack("C*")
    end
    data << ";"
  end

  def delays(webp)
    webp.scan(/ANMF.{16}(.{3})/mn).flatten.map { |duration| (duration + "\0").unpack1("V") }
  end

  def with_xmp(bytes)
    webp = bytes.dup
    xml = '<x:xmpmeta xmlns:x="adobe:ns:meta/">private</x:xmpmeta>'.b
    webp.setbyte(20, webp.getbyte(20) | 4)
    webp << "XMP " << [xml.bytesize].pack("V") << xml
    webp << "\0" if webp.bytesize.odd?
    webp[4, 4] = [webp.bytesize - 8].pack("V")
    webp
  end
end
