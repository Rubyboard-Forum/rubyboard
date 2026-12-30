require "test_helper"

class BoardImageTest < ActiveSupport::TestCase
  setup do
    @png = File.binread(Rails.root.join("test/fixtures/files/landscape.png"))
  end

  test "a PNG upload becomes a bounded JPEG regardless of the supplied name and media type" do
    upload = ActionDispatch::Http::UploadedFile.new(tempfile: StringIO.new(@png),
      filename: "--arg[opt];$(echo unsafe).svg", type: "image/svg+xml")
    upload.read(100)
    image = BoardImage.process!(upload)
    assert_equal Encoding::BINARY, image.encoding
    assert_image image, 1600, 800
    assert_operator pixel(image, 20, 40)[2], :>, 245
  end

  test "avatar crop keeps the green center and drops the blue outer stripes" do
    image = BoardImage.process!(StringIO.new(@png), avatar: true)
    assert_image image, 128, 128
    [4, 123].each do |x|
      assert_operator pixel(image, x, 64)[1], :>, 245
    end
    assert_image BoardImage.process!(StringIO.new(image)), 128, 128
  end

  test "EXIF rotation is applied once and both EXIF data and JPEG comments are removed" do
    image = BoardImage.process!(StringIO.new(@png))
    # A little-endian TIFF directory with orientation 6 (90 degrees clockwise).
    exif = "Exif\0\0II".b + [42, 8, 1, 274, 3, 1, 6, 0].pack("vVvvvVVV")
    image.insert(2, segment(0xe1, exif) + segment(0xfe, "private location"))
    rotated = BoardImage.process!(StringIO.new(image))
    assert_image rotated, 800, 1600
    refute_includes rotated, "Exif"
    refute_includes rotated, "private location"
    assert_image BoardImage.process!(StringIO.new(rotated)), 800, 1600
  end

  test "only a bounded read is requested before checking the size" do
    upload = Object.new
    def upload.read(limit)
      raise "Unbounded read" unless limit == BoardImage::MAX_BYTES + 1
      "x" * limit
    end
    error = assert_raises(BoardImage::Invalid) { BoardImage.process!(upload) }
    assert_match(/5 MB/, error.message)
  end

  test "both formats enforce side length and pixel budgets before decoding" do
    [[8193, 1], [1, 8193], [5000, 5000]].each do |width, height|
      png = @png.dup
      png[16, 8] = [width, height].pack("NN")
      jpeg = "\xff\xd8".b + segment(0xe1, "fake\xff\xc0".b) +
        segment(0xc2, [8, height, width, 1, 1, 17, 0].pack("CnnCCCC")) + "\xff\xd9".b
      [png, jpeg].each do |bytes|
        error = assert_raises(BoardImage::Invalid) { BoardImage.process!(StringIO.new(bytes)) }
        assert_match(/megapixels/, error.message)
      end
    end
  end

  test "missing data, disguised formats, corrupt segments and broken pixels fail safely" do
    assert_raises(BoardImage::Invalid) { BoardImage.process!(nil) }
    broken_pixels = @png.dup
    broken_pixels[45, 50] = "\0" * 50
    ["", "<svg></svg>", "GIF89a", "RIFF....WEBP", @png.byteslice(0, 40), broken_pixels,
      "\xff\xd8\xff\xe1\0\0\xff\xd9".b, "\xff\xd8\xff\xc0\x00\x0b\x08\0\x01\0\x01\x01\x01\x11\0\xff\xd9".b].each do |bytes|
      upload = ActionDispatch::Http::UploadedFile.new(tempfile: StringIO.new(bytes),
        filename: "private-name.jpg", type: "image/jpeg")
      error = assert_raises(BoardImage::Invalid) { BoardImage.process!(upload) }
      refute_match(/private-name|tmp|vips/, error.message)
    end
  end

  private

  def segment(marker, data)
    [0xff, marker, data.bytesize + 2].pack("CCn") + data
  end

  def assert_image(image, width, height)
    assert image.start_with?("\xff\xd8\xff".b)
    assert image.end_with?("\xff\xd9".b)
    assert_match(/: #{width}x#{height} .*jpegload/, inspect_image(image, "vipsheader"))
  end

  def pixel(image, x, y)
    inspect_image(image, "vips", "getpoint", x.to_s, y.to_s).split.map(&:to_i)
  end

  def inspect_image(image, command, *args)
    Dir.mktmpdir do |dir|
      path = File.join(dir, "result.jpg")
      File.binwrite(path, image)
      argv = command == "vips" ? [command, args.first, path, *args.drop(1)] : [command, path]
      IO.popen(argv, &:read)
    end
  end
end
