require "zip"
require "json"
require "zlib"

# Theme packs are read in memory. An uploaded name is never a disk path.
# The same parser is used for bundled samples and owner uploads.
class ExtensionPackage
  MAX_SIZE = 5.megabytes
  MAX_MANIFEST = 16.kilobytes
  MAX_ARTWORK = MAX_SIZE - 32.kilobytes
  MANIFEST = "manifest.json"
  IMAGE_NAME = /\A([a-z]+)\.(?:png|jpe?g)\z/
  METHODS = [Zip::COMPRESSION_METHOD_DEFLATE, Zip::COMPRESSION_METHOD_STORE].freeze

  attr_reader :manifest, :images

  def initialize(bytes)
    unless bytes.is_a?(String) && bytes.bytesize.between?(1, MAX_SIZE)
      raise BoardExtension::Invalid, "Choose a package up to 5 MB."
    end

    files = bytes.b.start_with?("PK\x03\x04".b) ? unpack(bytes.b) : { MANIFEST => bytes }
    text = files.delete(MANIFEST).dup.force_encoding("UTF-8")
    unless text.bytesize <= MAX_MANIFEST && text.valid_encoding?
      raise BoardExtension::Invalid, "The manifest must be UTF-8 JSON up to 16 KB."
    end

    @manifest = JSON.parse(text, max_nesting: 6, allow_duplicate_key: false)
    BoardExtension.validate_manifest!(@manifest)
    if files.any? && @manifest["kind"] != "theme"
      raise BoardExtension::Invalid, "Only themes can contain artwork."
    end
    @images = files.to_h { |slot, data| [slot, ThemeImage.convert(slot, data)] }
    self.class.check_size!(@images.values.sum(&:bytesize))
  rescue JSON::ParserError, EncodingError
    raise BoardExtension::Invalid, "Use valid UTF-8 JSON with each field listed once."
  end

  def self.read_upload(file)
    raise BoardExtension::Invalid, I18n.t("extensions.choose_file") unless file.is_a?(ActionDispatch::Http::UploadedFile)
    file.read(MAX_SIZE + 1)
  end

  def self.check_size!(size)
    return if size <= MAX_ARTWORK

    raise BoardExtension::Invalid, "The processed theme is too large to share. Try a smaller banner or background."
  end

  def self.download(extension)
    manifest = JSON.pretty_generate(extension.portable_manifest) + "\n"
    images = extension.theme_images.order(:slot).to_a
    return ["json", manifest] if images.empty?

    data = Zip::OutputStream.write_buffer do |zip|
      zip.put_next_entry(MANIFEST)
      zip.write(manifest)
      images.each do |image|
        zip.put_next_entry(image.filename)
        zip.write(image.data)
      end
    end
    ["zip", data.string]
  end

  private

  def unpack(bytes)
    # A small, flat archive. Count entries before opening it, as ZIP tools
    # commonly collapse duplicate names. No comments, ZIP64 or split sets.
    trailer = bytes.byteslice(-22, 22)
    invalid_archive! unless trailer&.start_with?("PK\x05\x06".b)
    disk, start, here, total, length, offset, comment = trailer.unpack("@4vvvvVVv")
    invalid_archive! unless [disk, start, comment].all?(&:zero?) && here == total &&
      total.between?(1, ThemeImage::SLOTS.length + 1) && offset + length == bytes.bytesize - 22

    files = {}
    remaining = MAX_SIZE
    Zip::File.open_buffer(StringIO.new(bytes)) do |archive|
      invalid_archive! unless archive.entries.length == total
      archive.each do |entry|
        slot = entry.name == MANIFEST ? MANIFEST : IMAGE_NAME.match(entry.name)&.[](1)
        unless (slot == MANIFEST ? entry.name == MANIFEST : ThemeImage::SLOTS.include?(slot)) && !files.key?(slot) && entry.file? && !entry.encrypted? && METHODS.include?(entry.compression_method)
          raise BoardExtension::Invalid, "Use manifest.json and one PNG or JPEG per artwork slot at the top level of the ZIP."
        end

        limit = slot == MANIFEST ? [MAX_MANIFEST, remaining].min : remaining
        invalid_archive! unless entry.size.between?(1, limit)
        contents = entry.get_input_stream { |io| io.read(entry.size + 1) }
        invalid_archive! unless contents && contents.bytesize == entry.size && Zlib.crc32(contents) == entry.crc
        remaining -= entry.size
        files[slot] = contents
      end
    end
    raise BoardExtension::Invalid, "The ZIP needs a manifest.json file." unless files.key?(MANIFEST)
    files
  rescue Zip::Error, Zlib::Error, ArgumentError, IOError, TypeError, RangeError, NotImplementedError
    invalid_archive!
  end

  def invalid_archive!
    raise BoardExtension::Invalid, "Use a complete, unencrypted ZIP up to 5 MB before and after unpacking."
  end
end
