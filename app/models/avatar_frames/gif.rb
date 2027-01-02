class AvatarFrames::Gif < AvatarFrames
  def filename = "source.gif"

  def read
    @offset = 0
    @blocks = 0
    header = take(13)
    canvas!(*@bytes.unpack("vv", offset: header + 6))
    global = colour_table(@bytes.getbyte(10))
    loop do
      case byte
      when 0x21
        extension
      when 0x2c
        left, top, w, h, flags = @bytes.unpack("vvvvC", offset: take(9))
        frame!(left, top, w, h)
        raise BoardImage::Invalid unless colour_table(flags) || global
        raise BoardImage::Invalid unless byte.between?(2, 8)
        raise BoardImage::Invalid unless sub_blocks.positive?
      when 0x3b
        raise BoardImage::Invalid unless @offset == @bytes.bytesize && count.positive?
        return self
      else
        raise BoardImage::Invalid
      end
    end
  end

  private

  def take(length)
    start = @offset
    @offset += length
    raise BoardImage::Invalid if @offset > @bytes.bytesize
    start
  end

  def byte = @bytes.getbyte(take(1))

  def colour_table(flags)
    return false if (flags & 0x80).zero?
    take(3 * (2 << (flags & 7)))
    true
  end

  def extension
    case byte
    when 0xf9
      raise BoardImage::Invalid unless byte == 4
      take(4)
      raise BoardImage::Invalid unless byte.zero?
    when 0xff, 0xfe
      sub_blocks
    else
      raise BoardImage::Invalid
    end
  end

  def sub_blocks
    total = 0
    loop do
      # Limit work on streams padded with tiny blocks and comment extensions.
      raise BoardImage::Invalid if (@blocks += 1) > 65_536
      length = byte
      return total if length.zero?
      take(length)
      total += length
    end
  end
end
