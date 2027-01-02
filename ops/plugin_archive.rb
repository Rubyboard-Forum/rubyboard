# frozen_string_literal: true

require "digest"
require "json"
require "stringio"
require "zip"

module BoardPluginTool
  class Invalid < StandardError; end

  class Archive
    Item = Data.define(:path, :data)
    MAX_ARCHIVE = 16 * 1024 * 1024
    MAX_EXPANDED = 24 * 1024 * 1024
    MAX_FILE = 8 * 1024 * 1024
    MAX_ENTRIES = 256
    MAX_MANIFEST = 16 * 1024
    MAX_DEPTH = 8
    SLUG = /\A[a-z][a-z0-9-]{1,39}\z/
    SEGMENT = /\A[a-zA-Z0-9_][a-zA-Z0-9_-]*(?:\.[a-zA-Z0-9][a-zA-Z0-9_-]*)*\z/
    RESERVED_SEGMENT = /\A(?:aux|con|com[1-9]|lpt[1-9]|nul|prn)(?:\.|\z)/i
    END_RECORD = "PK\x05\x06".b.freeze
    CENTRAL_RECORD = "PK\x01\x02".b.freeze
    DESCRIPTOR = 0x08074b50
    ALLOWED_EXTRA = [0x000a, 0x5455, 0x5855, 0x7855, 0x7875].freeze # Time and Unix ownership metadata only.
    ASSET_TYPES = %w[.css .js .svg .png .jpg .jpeg .gif .webp .ico .woff .woff2].freeze

    attr_reader :digest, :slug, :name, :version, :files, :directories

    def initialize(filename, expected_digest: nil)
      @data = read_regular_file(filename)
      @digest = Digest::SHA256.hexdigest(@data)
      raise Invalid, "SHA-256 does not match the reviewed archive." if expected_digest && expected_digest != digest

      names, central_offset = central_names
      @slug = validate_paths(names)
      entries = Zip::File.open_buffer(StringIO.new(@data, "rb")).entries
      raise Invalid, "ZIP contains ambiguous entry names." unless entries.map { |entry| entry.name.b }.sort == names.sort

      @files = read_entries(entries.sort_by(&:local_header_offset), central_offset).freeze
      @directories = names.select { |path| path.end_with?("/") }.map { |path| path_to_install(path) }.compact.freeze
      read_manifest
    rescue Zip::Error, Zlib::Error => error
      raise Invalid, "ZIP could not be read (#{error.class.name.split('::').last})."
    ensure
      @data = nil
    end

    private

    def read_regular_file(filename)
      path = File.expand_path(filename)
      raise Invalid, "Choose an archive reached through a path with no symbolic links." unless File.realpath(path) == path

      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK | File::BINARY) do |file|
        info = file.stat
        unless info.file? && info.nlink == 1 && info.size.between?(22, MAX_ARCHIVE)
          raise Invalid, "Choose a regular, unlinked ZIP up to 16 MiB."
        end
        data = file.read(MAX_ARCHIVE + 1) || "".b
        raise Invalid, "ZIP exceeds 16 MiB." if data.bytesize > MAX_ARCHIVE

        data.freeze
      end
    end

    def central_names
      ending = @data.rindex(END_RECORD)
      raise Invalid, "ZIP has no complete end record." unless ending && ending >= @data.bytesize - 65_557 && ending + 22 <= @data.bytesize

      disk, central_disk, local_count, count, size, offset, comment_size = @data.byteslice(ending + 4, 18).unpack("vvvvVVv")
      unless disk.zero? && central_disk.zero? && count == local_count && count.between?(1, MAX_ENTRIES) &&
          ending + 22 + comment_size == @data.bytesize && offset + size == ending
        raise Invalid, "ZIP uses unsupported volumes, ZIP64 or entry counts, or its directory has an invalid size."
      end
      cursor = offset
      names = Array.new(count) do
        unless cursor + 46 <= ending && @data.byteslice(cursor, 4) == CENTRAL_RECORD
          raise Invalid, "ZIP has a malformed central directory."
        end
        method = @data.byteslice(cursor + 10, 2).unpack1("v")
        name_size, extra_size, comment, start_disk = @data.byteslice(cursor + 28, 8).unpack("v4")
        start = cursor + 46
        cursor = start + name_size + extra_size + comment
        unless start_disk.zero? && name_size.positive? && cursor <= ending
          raise Invalid, "ZIP has an invalid central directory entry."
        end
        check_extra(@data.byteslice(start + name_size, extra_size))
        name = @data.byteslice(start, name_size)
        if name.end_with?("/") && method != Zip::Entry::STORED
          raise Invalid, "ZIP directory entry uses an unsupported compression method."
        end
        name
      end
      raise Invalid, "ZIP has extra records in its central directory." unless cursor == ending

      [names, offset]
    end

    def validate_paths(names)
      root = names.first.split("/").first
      raise Invalid, "ZIP must contain a single folder named for the add-on slug." unless root&.match?(SLUG)

      explicit = {}
      spellings = {}
      parents = []
      names.each do |name|
        directory = name.end_with?("/")
        path = name.delete_suffix("/")
        parts = path.split("/", -1)
        unless path.bytesize <= 240 && parts.length <= MAX_DEPTH && parts.first == root && parts.all? { |part| safe_segment?(part) }
          raise Invalid, "ZIP contains a path outside the allowed add-on tree."
        end
        key = path.downcase
        raise Invalid, "ZIP contains a duplicate path." if explicit.key?(key)

        explicit[key] = directory
        parts.each_index do |i|
          prefix = parts.take(i + 1).join("/")
          folded = prefix.downcase
          if spellings.key?(folded) && spellings[folded] != prefix
            raise Invalid, "ZIP contains conflicting spellings of a path."
          end
          spellings[folded] = prefix
          parents << folded if i < parts.length - 1
        end
        unless allowed_path?(root, parts.drop(1), directory: directory)
          raise Invalid, "ZIP contains an unsupported file or directory."
        end
      end
      if parents.any? { |path| explicit[path] == false }
        raise Invalid, "ZIP uses a file as a directory."
      end
      root
    end

    def safe_segment?(part)
      part.bytesize.between?(1, 80) && SEGMENT.match?(part) && !RESERVED_SEGMENT.match?(part)
    end

    def allowed_path?(root, parts, directory:)
      return directory if parts.empty?

      folder, namespace, *rest = parts
      ruby_namespace = root.tr("-", "_")
      return %w[manifest.json addon.rb README.md].include?(folder) if parts.one? && !directory

      case folder
      when "assets"
        (namespace.nil? || namespace == root) && (directory || rest.any? && ASSET_TYPES.include?(File.extname(rest.last)))
      when "views"
        (namespace.nil? || namespace == ruby_namespace) && (directory || rest.any? && rest.last.match?(/\.(?:html|text|json)\.erb\z/))
      when "models", "controllers"
        return true if !directory && namespace == "#{ruby_namespace}.rb" && rest.empty?

        (namespace.nil? || namespace == ruby_namespace) && (directory || rest.any? && File.extname(rest.last) == ".rb")
      when "locales"
        directory ? parts.one? : parts.size == 2 && namespace.match?(/\A#{Regexp.escape(ruby_namespace)}\.[a-z]{2,3}(?:-[a-zA-Z0-9]{2,8})*\.yml\z/)
      else
        false
      end
    end

    def check_extra(extra)
      until extra.empty?
        kind, length = extra.unpack("v2")
        unless ALLOWED_EXTRA.include?(kind) && length && 4 + length <= extra.bytesize
          raise Invalid, "ZIP contains an unsupported or malformed extra field."
        end
        extra = extra.byteslice(4 + length..)
      end
    end

    def read_entries(entries, central_offset)
      cursor = 0
      total = 0
      entries.each_with_index.filter_map do |entry, i|
        following = entries[i + 1]&.local_header_offset || central_offset
        unless entry.local_header_offset == cursor && following <= central_offset
          raise Invalid, "ZIP contains misplaced or overlapping file data."
        end
        validate_member(entry, following)
        cursor = following
        next if entry.directory?

        total += entry.size
        raise Invalid, "Expanded ZIP exceeds 24 MiB." if total > MAX_EXPANDED

        path = path_to_install(entry.name)
        cap = path == "manifest.json" ? MAX_MANIFEST : MAX_FILE
        raise Invalid, "ZIP member exceeds its size limit." if entry.size > cap

        data = entry.get_input_stream { |stream| stream.read(entry.size + 1) }.to_s.b
        unless data.bytesize == entry.size && Zlib.crc32(data) == entry.crc
          raise Invalid, "ZIP member size or checksum is invalid."
        end
        Item.new(path, data.freeze)
      end
    end

    def validate_member(entry, following)
      file_type = (entry.external_file_attributes >> 16) & 0o170000
      expected_type = entry.directory? ? 0o040000 : 0o100000
      unless [0, expected_type].include?(file_type) && !entry.symlink? && !entry.zip64? && !entry.aes? &&
          (entry.external_file_attributes & 0x400).zero? && (entry.gp_flags & ~0x080e).zero? &&
          [Zip::Entry::STORED, Zip::Entry::DEFLATED].include?(entry.compression_method) &&
          entry.directory? == entry.name.end_with?("/")
        raise Invalid, "ZIP contains a linked, encrypted or unsupported entry."
      end
      if entry.directory? && (!entry.size.zero? || !entry.compressed_size.zero? || !entry.crc.zero?)
        raise Invalid, "ZIP directory entry contains file data."
      end
      if entry.compression_method == Zip::Entry::STORED && entry.compressed_size != entry.size
        raise Invalid, "ZIP stored file has inconsistent sizes."
      end

      offset = entry.local_header_offset
      unless offset + 30 <= following && @data.byteslice(offset, 4) == "PK\x03\x04".b
        raise Invalid, "ZIP has an invalid local header."
      end
      flags, method, crc, compressed, expanded, name_size, extra_size = @data.byteslice(offset + 6, 24).unpack("vvx4VVVvv")
      start_name = offset + 30
      start_extra = start_name + name_size
      data_end = start_extra + extra_size + entry.compressed_size
      unless flags == entry.gp_flags && method == entry.compression_method && data_end <= following &&
          @data.byteslice(start_name, name_size) == entry.name.b
        raise Invalid, "ZIP local header disagrees with its directory."
      end
      check_extra(@data.byteslice(start_extra, extra_size))
      actual = [crc, compressed, expanded]
      expected = [entry.crc, entry.compressed_size, entry.size]
      tail = @data.byteslice(data_end, following - data_end)
      return if flags & 8 == 0 && actual == expected && tail.empty?
      return if flags & 8 != 0 && actual.zip(expected).all? { |left, right| left.zero? || left == right } &&
        (tail == expected.pack("V3") || tail == [DESCRIPTOR, *expected].pack("V4"))

      raise Invalid, "ZIP has inconsistent entry sizes, checksums or trailing records."
    end

    def path_to_install(name)
      name.delete_suffix("/").split("/", 2)[1]
    end

    def read_manifest
      manifest = files.find { |item| item.path == "manifest.json" }
      unless manifest && files.any? { |item| item.path == "addon.rb" && !item.data.empty? }
        raise Invalid, "The add-on folder must contain manifest.json and addon.rb."
      end
      json = manifest.data.dup.force_encoding(Encoding::UTF_8)
      raise Invalid, "Manifest must be UTF-8 JSON." unless json.valid_encoding?

      data = JSON.parse(json, allow_duplicate_key: false, max_nesting: 12)
      unless data.is_a?(Hash) && data.keys.sort == %w[api kind name options slug version] &&
          data["api"].eql?(2) && data["kind"] == "plugin" && data["slug"] == slug &&
          valid_label?(data["name"], 50) && data["version"].is_a?(String) && data["version"].match?(/\A[0-9]{1,4}(?:\.[0-9]{1,4}){2}\z/)
        raise Invalid, "Expected a matching RubyBoard API 2 code plugin manifest."
      end
      options = data["options"]
      component = options.is_a?(Hash) && options["component"] == slug.tr("-", "_")
      inline = component && options.keys.sort == %w[audience component] && %w[everyone members].include?(options["audience"])
      panel = component && [%w[audience component heading hook text], %w[audience component heading hook lines text]].include?(options.keys.sort) &&
          %w[before_forums after_forums forum_header after_topic].include?(options["hook"]) &&
          %w[everyone members guests].include?(options["audience"]) && valid_label?(options["heading"], 60) &&
          (options["text"] == "" || valid_label?(options["text"], 300)) &&
          (!options.key?("lines") || options["lines"].is_a?(Integer) && options["lines"].between?(1, 50))
      raise Invalid, "Invalid code plugin component or panel settings." unless inline || panel
      @name = data.fetch("name").freeze
      @version = data.fetch("version").freeze
    rescue JSON::ParserError
      raise Invalid, "Manifest must be a single valid JSON object with no repeated keys."
    end

    def valid_label?(value, max_length)
      value.is_a?(String) && value.length <= max_length && value.match?(/[^\p{Space}]/) && !value.match?(/[\p{C}\p{Zl}\p{Zp}<>]/)
    end
  end
end
