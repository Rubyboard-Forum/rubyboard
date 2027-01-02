class AvatarImage
  def self.convert!(upload)
    raise BoardImage::Invalid unless upload.is_a?(ActionDispatch::Http::UploadedFile)
    bytes = BoardImage.read_upload(upload)
    frames = AvatarFrames.read(bytes)
    return [BoardImage.new(bytes).convert(true), nil] unless frames

    Dir.mktmpdir("avatar-") do |dir|
      source = frames.filename
      File.binwrite(File.join(dir, source), bytes)
      animation = encode_animation(dir, source) if frames.count > 1
      poster = BoardImage.jpeg_thumbnail!(dir, animation ? "avatar.webp" : source, avatar: true)
      [poster, animation]
    end
  rescue AvatarFrames::LimitExceeded
    raise BoardImage::Invalid, I18n.t("ui.avatar_too_large")
  rescue BoardImage::Invalid, SystemCallError, IOError
    raise BoardImage::Invalid, I18n.t("ui.avatar_invalid")
  end

  def self.animation?(bytes)
    image = AvatarFrames::Webp.new(bytes).read
    image.count > 1 && image.width <= 128 && image.height <= 128 && !image.metadata?
  rescue BoardImage::Invalid
    false
  end

  def self.encode_animation(dir, source)
    # Cropping the tall multipage image discards frames. Fit each frame here
    # and let object-fit crop it to the same square as the JPEG poster.
    BoardImage.thumbnail!(dir, "#{source}[n=-1]", "avatar.webp[lossless=true,effort=3,keep=none]",
      ["128", "--height=128", "--size=down"])
    bytes = File.binread(File.join(dir, "avatar.webp"), BoardImage::MAX_BYTES + 1)
    raise BoardImage::Invalid unless bytes && animation?(bytes)
    bytes
  end

  private_class_method :encode_animation
end
