class AvatarFrames::Webp < AvatarFrames
  def filename = "source.webp"

  def read
    invalid! unless @bytes.byteslice(0, 4) == "RIFF" && @bytes.byteslice(8, 4) == "WEBP"
    invalid! unless @bytes.unpack1("V", offset: 4) == @bytes.bytesize - 8

    animation = false
    started = false
    chunks(12, @bytes.bytesize) do |tag, offset, size|
      case tag
      when "VP8X"
        invalid! unless offset == 20 && size == 10
        flags = @bytes.unpack1("V", offset: offset)
        invalid! unless (flags & ~0x3e).zero?
        animation = (flags & 2) != 0
        @metadata = (flags & 0x2c) != 0
        canvas!(uint24(offset + 4) + 1, uint24(offset + 7) + 1)
      when "ANIM"
        invalid! unless animation && !started && size == 6
        started = true
      when "ANMF"
        invalid! unless started && size >= 16
        frame!(uint24(offset) * 2, uint24(offset + 3) * 2, uint24(offset + 6) + 1, uint24(offset + 9) + 1)
        check_frame(offset, size)
      when "VP8 ", "VP8L"
        invalid! if animation || count.positive?
        w, h = dimensions(tag, offset, size)
        canvas!(w, h) unless width
        invalid! unless w == width && h == height
        frame!(0, 0, w, h)
      when "ALPH"
        invalid! if animation || count.positive? || !width || @alpha || size.zero?
        @alpha = true
      when "ICCP", "EXIF", "XMP "
        @metadata = true
      else
        invalid!
      end
    end
    invalid! if count.zero?
    self
  end

  def metadata? = !!@metadata

  private

  def invalid! = raise BoardImage::Invalid

  def uint24(at)
    @bytes.getbyte(at) | (@bytes.getbyte(at + 1) << 8) | (@bytes.getbyte(at + 2) << 16)
  end

  # RIFF lengths exclude the padding byte following odd-sized chunks.
  def chunks(at, stop)
    seen = 0
    while at < stop
      invalid! if at + 8 > stop || (seen += 1) > 256
      tag, size = @bytes.unpack("a4V", offset: at)
      data = at + 8
      at = data + size + (size & 1)
      invalid! if at > stop
      yield tag, data, size
    end
  end

  def check_frame(offset, size)
    invalid! if @bytes.getbyte(offset + 15) > 3
    alpha = image = false
    chunks(offset + 16, offset + size) do |tag, pos, len|
      invalid! if image
      if tag == "ALPH"
        invalid! if alpha || len.zero?
        alpha = true
      else
        w, h = dimensions(tag, pos, len)
        invalid! unless w == uint24(offset + 6) + 1 && h == uint24(offset + 9) + 1
        image = true
      end
    end
    invalid! unless image
  end

  # An inner bitstream must fit its declared frame, even on a small canvas.
  def dimensions(tag, pos, len)
    case tag
    when "VP8L"
      invalid! unless len >= 5 && @bytes.getbyte(pos) == 0x2f
      bits = @bytes.unpack1("V", offset: pos + 1)
      invalid! unless (bits >> 29).zero?
      [(bits & 0x3fff) + 1, ((bits >> 14) & 0x3fff) + 1]
    when "VP8 "
      invalid! unless len >= 10 && @bytes.getbyte(pos).even? && @bytes.byteslice(pos + 3, 3) == "\x9d\x01\x2a".b
      @bytes.unpack("vv", offset: pos + 6).map { |value| value & 0x3fff }
    else
      invalid!
    end
  end
end
