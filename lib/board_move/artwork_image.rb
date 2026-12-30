require "tmpdir"
require_relative "artwork_record"
require_relative "../../app/models/board_image"

module BoardMove
  # Only the first frame is public. Preserve the exact input separately to
  # allow an owner to recover animation and provenance from a private export.
  class ArtworkImage
    attr_reader :png, :width, :height

    def initialize(bytes)
      raise Invalid, "Artwork is empty or too large" unless bytes.bytesize.between?(1, ArtworkRecord::MAX_BYTES)
      bytes = bytes.b
      if bytes.start_with?(BoardImage::PNG_HEADER) && bytes.end_with?(BoardImage::PNG_END)
        dimensions!(*bytes.unpack("@16NN"))
        format = "png"
      elsif bytes.start_with?("GIF87a", "GIF89a") && bytes.end_with?(";")
        dimensions!(*bytes.unpack("@6vv"))
        format = "gif"
      else
        dimensions!(*BoardImage.jpeg_size(bytes))
        format = "jpg"
      end
      @png = convert(bytes, format, "png")
      raise Invalid, "Invalid artwork preview" unless @png.start_with?(BoardImage::PNG_HEADER) && @png.end_with?(BoardImage::PNG_END)
      @width, @height = @png.unpack("@16NN")
      dimensions!(@width, @height)
    rescue BoardImage::Invalid
      raise Invalid, "Expected a PNG, GIF or JPEG"
    end

    def gif
      @gif ||= convert(@png, "png", "gif")
    end

    private

    def dimensions!(width, height)
      unless [width, height].all? { |n| n && n.between?(1, 192) }
        raise Invalid, "Artwork must fit within 192 pixels per side"
      end
    end

    def convert(bytes, format, output)
      Dir.mktmpdir("board-artwork-") do |dir|
        input = "source.#{format}"
        target = "preview.#{output}"
        File.binwrite(File.join(dir, input), bytes)
        BoardImage.thumbnail!(dir, input, "#{target}[keep=none]", ["192", "--height=192", "--size=down"])
        result = File.binread(File.join(dir, target), ArtworkRecord::MAX_BYTES + 1)
        raise Invalid, "Artwork preview too large" unless result && result.bytesize.between?(1, ArtworkRecord::MAX_BYTES)
        result
      end
    rescue BoardImage::Invalid, SystemCallError, IOError
      raise Invalid, "Artwork could not be decoded"
    end
  end
end
