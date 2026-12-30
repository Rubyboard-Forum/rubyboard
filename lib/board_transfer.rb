require "digest"
require "json"
require "pathname"
require_relative "board_transfer/counter"

# Shared by Rails and the separate command on the PHP forum host.
# A stream keeps memory bounded even for a very long discussion.
module BoardTransfer
  class Invalid < StandardError; end
  ENGINES = %w[rubyboard phpbb30 phpbb31 phpbb32 phpbb33 smf11 smf20 smf21 mybb18].freeze
  FORMAT = "rubyboard-discussions/1"
  MAX_LINE = 512 * 1024

  # A post can consist entirely of its attachments. Text-only readers see
  # an explanation, while a private move can restore the exact empty body.
  NO_TEXT = "[No text in original post]"

  def self.valid_views?(value) = Counter.valid?(value)

  # An omitted subject follows the topic title. An explicitly empty subject
  # must survive a return to a board that permits replies without a heading.
  def self.valid_post_subject?(value)
    value.is_a?(String) && value.valid_encoding? && value.length <= 255 &&
      !value.match?(/[[:cntrl:]\u2028\u2029]/)
  end

  def self.post_text(body)
    return { body: body } unless body.is_a?(String) && body.match?(/\A[[:space:]]*\z/)
    { body: NO_TEXT, empty_body: body }
  end

  def self.original_body(row)
    body = row.fetch("body")
    return body unless row.key?("empty_body")
    original = row.fetch("empty_body")
    unless body == NO_TEXT && original.is_a?(String) && original.match?(/\A[[:space:]]*\z/)
      raise Invalid, "Invalid empty post marker"
    end
    original
  end

  def self.new_file(path)
    path = Pathname.new(path.to_s)
    parent = path.parent
    unless path.absolute? && parent.realpath == parent && parent.stat.owned? &&
        (parent.stat.mode & 0o077).zero? && !path.ascend.any? { |dir| dir.basename.to_s == "public" }
      raise Invalid, "Choose an absolute path in a mode 0700 directory outside the web root"
    end
    File.open(path, "wbx", 0o600) { |io| yield io }
  end

  class Writer
    def initialize(io, engine)
      @io = io
      @digest = Digest::SHA256.new
      @counts = Hash.new(0)
      write(format: FORMAT, engine: engine)
    end

    def add(type, **data)
      required = { "forum" => %i[name], "topic" => %i[title], "post" => %i[name body] }.fetch(type)
      required.each do |field|
        value = data[field]
        if !value.is_a?(String) || !value.valid_encoding? || value.strip.empty? || value.include?("\0")
          raise Invalid, "Invalid #{field} on #{type} #{data[:id]}. Review the source copy"
        end
      end
      if type == "topic" && data.key?(:views) && !BoardTransfer.valid_views?(data[:views])
        raise Invalid, "Invalid topic view count"
      end
      if type == "post" && data.key?(:subject) && !BoardTransfer.valid_post_subject?(data[:subject])
        raise Invalid, "Invalid subject on post #{data[:id]}"
      end
      @counts[type] += 1
      write(data.merge(type: type))
    end

    def finish
      raise Invalid, "No forums selected" if @counts["forum"].zero?
      @io.puts JSON.generate(counts: @counts, sha256: @digest.hexdigest)
      @counts
    end

    private

    def write(row)
      line = JSON.generate(row) + "\n"
      raise Invalid, "Row exceeds #{MAX_LINE} bytes" if line.bytesize > MAX_LINE
      @digest.update(line)
      @io.write(line)
    end
  end

  class Reader
    attr_reader :engine, :counts, :digest

    def initialize(file)
      @file = file
    end

    def each
      @counts = Hash.new(0)
      hash = Digest::SHA256.new
      last = nil
      File.open(@file, "r:UTF-8") do |io|
        raise Invalid, "Expected a regular file" unless io.stat.file?
        io.each_line(MAX_LINE + 1) do |line|
          raise Invalid, "Invalid line #{io.lineno}" unless line.valid_encoding? && line.end_with?("\n") && line.bytesize <= MAX_LINE
          data = JSON.parse(line, max_nesting: 4, allow_duplicate_key: false)
          raise Invalid, "Expected a record" unless data.is_a?(Hash)
          if data.key?("sha256")
            raise Invalid, "Incomplete package" unless io.eof? && @counts["forum"] > 0 && last != "topic"
            @digest = hash.hexdigest
            raise Invalid, "Checksum or totals mismatch" unless data["sha256"] == digest && data["counts"] == @counts
            return @counts
          end
          hash.update(line)
          if io.lineno == 1
            @engine = data["engine"]
            raise Invalid, "Unknown format" unless data["format"] == FORMAT && ENGINES.include?(engine)
            next
          end
          type = data["type"]
          valid = case type
          when "forum" then last != "topic" && text?(data["name"])
          when "topic" then %w[forum post].include?(last) && text?(data["title"]) &&
            BoardTransfer.valid_views?(data.fetch("views", 0)) && [true, false].include?(data["pinned"]) && [true, false].include?(data["locked"])
          when "post" then %w[topic post].include?(last) && text?(data["body"]) && text?(data["name"]) &&
            (!data.key?("subject") || BoardTransfer.valid_post_subject?(data["subject"])) &&
            integer?(data["author"], 0) && data["time"].is_a?(Integer) && data["time"].between?(0, 4_294_967_295)
          end
          raise Invalid, "Bad #{type.to_s[0,12]} record at line #{io.lineno}" unless valid && integer?(data["id"], 1)
          @counts[type] += 1
          yield data
          last = type
        end
      end
      raise Invalid, "Missing end of package"
    rescue JSON::ParserError
      raise Invalid, "Invalid JSON record"
    end

    private

    def text?(value) = value.is_a?(String) && !value.strip.empty? && !value.include?("\0")
    def integer?(value, min) = value.is_a?(Integer) && value.between?(min, 2**63 - 1)
  end
end
