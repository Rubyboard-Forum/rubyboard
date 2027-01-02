require "tmpdir"

class BoardImage
  class Invalid < StandardError
    def initialize(message = "Choose a valid JPEG or PNG image.")
      super(message)
    end
  end

  MAX_BYTES = 5 * 1024 * 1024
  MAX_PIXELS = 20_000_000
  MAX_SIDE = 8192
  PNG_HEADER = "\x89PNG\r\n\x1a\n\0\0\0\rIHDR".b.freeze
  PNG_END = "\0\0\0\0IEND\xaeB\x60\x82".b.freeze
  JPEG_HEADER = "\xff\xd8\xff".b.freeze
  JPEG_END = "\xff\xd9".b.freeze

  def self.read_upload(upload)
    raise Invalid unless upload.respond_to?(:read)
    upload.rewind if upload.respond_to?(:rewind)
    bytes = upload.read(MAX_BYTES + 1)
    raise Invalid unless bytes.is_a?(String)
    raise Invalid, "Choose an image of 5 MB or less." if bytes.bytesize > MAX_BYTES
    bytes.b
  end

  def self.process!(upload, avatar: false)
    new(read_upload(upload)).convert(avatar)
  rescue SystemCallError, IOError
    raise Invalid, "The image could not be processed. Please try again."
  end

  def self.jpeg_size(bytes)
    new(bytes.b).jpeg_size
  end

  def initialize(bytes)
    @bytes = bytes
  end

  def jpeg_size
    width, height = jpeg_dimensions
    check_dimensions!(width, height)
    [width, height]
  end

  def convert(avatar)
    with_source { |dir, input| BoardImage.jpeg_thumbnail!(dir, input, avatar: avatar) }
  end

  # Logos, tiled backgrounds and forum icons often have transparent
  # edges. Keep that alpha channel while removing all embedded metadata.
  def theme_artwork(width, height)
    with_source do |dir, input|
      size = [width.to_s, "--height=#{height}", "--size=down"]
      if input == "source.jpg"
        name, options, header, tail = "art.jpg", "Q=88,optimize_coding,keep=none", JPEG_HEADER, JPEG_END
      else
        name, options, header, tail = "art.png", "keep=none", PNG_HEADER, PNG_END
      end
      BoardImage.thumbnail!(dir, input, "#{name}[#{options}]", size)
      output = File.binread(File.join(dir, name), MAX_BYTES + 1)
      raise Invalid unless output && output.bytesize <= MAX_BYTES &&
        output.start_with?(header) && output.end_with?(tail)
      output
    end
  end

  private

  def with_source
    # Check the container before starting the decoder. Never use a supplied
    # filename, extension or Content-Type to select a loader or write a file.
    if @bytes.start_with?(PNG_HEADER) && @bytes.end_with?(PNG_END)
      check_dimensions!(*@bytes.unpack("@16NN"))
      input = "source.png"
    else
      check_dimensions!(*jpeg_dimensions)
      input = "source.jpg"
    end

    Dir.mktmpdir("board-image-") do |dir|
      File.binwrite(File.join(dir, input), @bytes)
      yield dir, input
    end
  end

  def check_dimensions!(width, height)
    raise Invalid unless width&.positive? && height&.positive?
    if width > MAX_SIDE || height > MAX_SIDE || width * height > MAX_PIXELS
      raise Invalid, "Choose an image up to 20 megapixels and 8,192 pixels per side."
    end
  end

  # Follow length-prefixed JPEG segments to the first frame header. Do not
  # confuse markers embedded inside EXIF thumbnails with the main frame.
  def jpeg_dimensions
    raise Invalid unless @bytes.start_with?(JPEG_HEADER) && @bytes.end_with?(JPEG_END)
    offset = 2
    1024.times do
      raise Invalid unless @bytes.getbyte(offset) == 0xff
      offset += 1 while @bytes.getbyte(offset) == 0xff
      marker = @bytes.getbyte(offset)
      offset += 1
      length = @bytes.unpack1("n", offset: offset)
      raise Invalid unless length && length >= 2 && offset + length <= @bytes.bytesize
      if [0xc0, 0xc1, 0xc2].include?(marker)
        raise Invalid if length < 11
        height, width = @bytes.unpack("nn", offset: offset + 3)
        return width, height
      end
      raise Invalid unless (0xe0..0xef).cover?(marker) || [0xdb, 0xc4, 0xdd, 0xfe].include?(marker)
      offset += length
    end
    raise Invalid
  end

  def self.jpeg_thumbnail!(dir, input, avatar:)
    size = avatar ? ["128", "--height=128", "--size=both", "--crop=centre"] : ["1600", "--height=1600", "--size=down"]
    thumbnail!(dir, input, "photo.jpg[Q=85,keep=none,background=255]", size)
    output = File.binread(File.join(dir, "photo.jpg"), MAX_BYTES + 1)
    raise Invalid unless output && output.bytesize <= MAX_BYTES && output.start_with?(JPEG_HEADER) && output.end_with?(JPEG_END)
    output
  end

  def self.thumbnail!(dir, input, output, size)
    # thumbnail bakes EXIF orientation into the pixels before the JPEG
    # writer strips metadata. The child has no application credentials.
    env = { "PATH" => "/usr/bin:/usr/local/bin:/bin", "TMPDIR" => dir, "VIPS_BLOCK_UNTRUSTED" => "1" }
    pid = Process.spawn(env, "vips", "thumbnail", input, output, *size,
      "--fail-on=warning", "--vips-concurrency=1", "--vips-cache-max-memory=33554432",
      chdir: dir, unsetenv_others: true, in: File::NULL, out: File::NULL, err: File::NULL,
      rlimit_cpu: 5, rlimit_as: 512 * 1024 * 1024, rlimit_fsize: MAX_BYTES, rlimit_nofile: 64, rlimit_core: 0)

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    until (result = Process.wait2(pid, Process::WNOHANG))
      raise Invalid if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      sleep 0.02
    end
    raise Invalid unless result.last.success?
  ensure
    if pid && !result
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
  end
end
