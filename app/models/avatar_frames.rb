# Read only the container headers. Pixel decoding stays in the limited vips child.
class AvatarFrames
  MAX_FRAMES = 120
  class LimitExceeded < BoardImage::Invalid; end

  attr_reader :width, :height, :count

  def self.read(bytes)
    case bytes
    when /\AGIF8[79]a/n then Gif.new(bytes).read
    when /\ARIFF.{4}WEBP/mn then Webp.new(bytes).read
    end
  end

  def initialize(bytes)
    @bytes = bytes
    @count = 0
    raise BoardImage::Invalid if bytes.bytesize > BoardImage::MAX_BYTES
  end

  private

  def canvas!(width, height)
    raise BoardImage::Invalid unless width.positive? && height.positive?
    raise LimitExceeded if width > BoardImage::MAX_SIDE || height > BoardImage::MAX_SIDE
    @width, @height = width, height
  end

  # A tiny patch still needs a whole canvas once the decoder composites it.
  def frame!(x, y, w, h)
    raise BoardImage::Invalid unless width && w.positive? && h.positive? && x + w <= width && y + h <= height
    @count += 1
    raise LimitExceeded if count > MAX_FRAMES || width * height * count > BoardImage::MAX_PIXELS
  end
end
