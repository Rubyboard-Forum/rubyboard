require "digest"
require "set"

module BoardMove
  # The editor and the PHP engines count characters differently. Transfer
  # one-based line numbers, then compute byte positions on the exact text
  # that passed review. No attachment ID is global across installations.
  class PhotoLayout
    FIELDS = %w[body_sha256 image line post type].freeze
    RUBY_TOKEN = /\A\{\{photo:([1-9]\d{0,18})\}\}\z/
    BBCODE = %r{\\[\\\[]|\[(/?)(b|s|i|u|list|code|quote|url|spoiler)(?:=[^\[\]\r\n]{1,2048})?\]}i
    NATIVE = %r{\\[\\\[]|\[(/?)(b|s|i|u|list|code|php|quote|nobbc|noparse|url|spoiler|pre|html)(?:[= \t][^\]\r\n]*)?\]}i
    OPAQUE = %w[code php nobbc noparse url pre html].freeze
    OPEN_FENCE = /\A\x60{3}[\w+#.-]{0,24}[ \t]*\z/
    CLOSE_FENCE = /\A\x60{3}[ \t]*\z/

    def initialize
      @rows = {}
      @images = Set.new
    end

    def add(row)
      unless row.keys.sort == FIELDS && row["type"] == "inline_photo" &&
          %w[image post line].all? { |key| positive?(row[key]) } &&
          row["line"] <= BoardTransfer::MAX_LINE && row["body_sha256"].is_a?(String) &&
          /\A[a-f0-9]{64}\z/.match?(row["body_sha256"])
        raise Invalid, "Invalid inline photo record"
      end
      lines = (@rows[row.fetch("post")] ||= {})
      line = row.fetch("line")
      raise Invalid, "Duplicate inline photo" if lines.key?(line) || !@images.add?(row["image"])
      lines[line] = row
    end

    def empty? = @rows.empty?
    def include?(post) = @rows.key?(post)
    def post_ids = @rows.keys
    def image?(id) = @images.include?(id)

    def verify_complete!
      raise Invalid, "Missing post for inline photo" unless empty?
    end

    # Each placement supplied by the source parser must consume exactly
    # one line. Keep the rest of the text, including CRLF, untouched.
    def self.export(package, post:, text:, placements:, engine:, markup: "plain", verified_markup: nil)
      return if placements.empty?
      saved = engine == "rubyboard" || verified_markup ? text : LegacyMarkup.normalize(text, engine)
      digest = Digest::SHA256.hexdigest(saved)
      pending = placements.group_by(&:first)
      seen = Set.new
      each_eligible_line(text, engine, markup, verified_markup: verified_markup) do |line, number, offset|
        next unless (matches = pending[offset])
        _, length, image = matches.first
        next unless matches.one? && length == line.bytesize && seen.add?(image)
        package.add("inline_photo", post: post, image: image, line: number, body_sha256: digest)
        pending.delete(offset)
      end
      if pending.any?
        package.add("issue", kind: "inline_photo", id: post, reason: "Only the first standalone placement outside quoted or protected text can be moved")
      end
    end

    # Return line => source image, after validating both the post digest
    # and the full marker. A native post cannot activate a RubyBoard token.
    def take(post, text, engine:, markup: "plain", verified_markup: nil)
      records = @rows.delete(post)
      return {} unless records
      digest = Digest::SHA256.hexdigest(text)
      selected = {}
      self.class.each_eligible_line(text, engine, markup, verified_markup: verified_markup) do |token, number, _|
        next unless (row = records[number])
        id = row.fetch("image")
        selected[number] = id if digest == row.fetch("body_sha256") && marker?(engine, token, id)
      end
      raise Invalid, "Inline photo does not match the reviewed post and line" unless selected.size == records.size
      selected
    end

    # The standalone PHP bridge cannot load the Rails renderer. Mirror its
    # block rules here, then check the resulting positions in Rails on import.
    def self.each_eligible_line(text, engine, markup, verified_markup: nil)
      native = engine != "rubyboard"
      # An authenticated original format determines which text is quoted or
      # protected, while native line endings and attachment syntax still
      # follow the actual native body and marker being validated.
      native_structure = native && verified_markup.nil?
      markup = verified_markup || markup
      raise Invalid, "Unknown post format" unless native_structure || %w[plain bbcode markdown].include?(markup)
      tags = native_structure ? NATIVE : BBCODE
      stack = []
      fenced = false
      offset = 0
      text.each_line.with_index(1) do |raw, number|
        start = offset
        offset += raw.bytesize
        line = native ? raw.chomp : raw.delete_suffix("\n")
        if native_structure || markup == "bbcode"
          yield line, number, start if stack.empty?
          next if !native_structure && stack.empty? && line.start_with?("> ")
          line.scan(tags) do |closing, name|
            next unless name
            current = name.downcase
            if !closing.empty?
              stack.pop if current == stack.last
            elsif !OPAQUE.include?(stack.last)
              stack << current
            end
          end
        elsif markup == "markdown" && (fenced || OPEN_FENCE.match?(line))
          fenced = !(fenced && CLOSE_FENCE.match?(line))
        else
          yield line, number, start
        end
      end
    end

    private

    def positive?(value) = value.is_a?(Integer) && value.between?(1, 2**63 - 1)

    def marker?(engine, text, id)
      case engine
      when "rubyboard" then RUBY_TOKEN.match(text)&.[](1) == id.to_s
      when "mybb18" then /\A\[attachment=#{id}\]\z/i.match?(text)
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        %r{\A\[attachment=\d+\][^\r\n]*\[/attachment\]\z}i.match?(text)
      when "smf20" then text == "[Photo attached below]"
      when "smf21"
        text == "[Photo attached below]" || %r{\A\[attach [^\]\r\n]*\bid=#{id}(?= |\])[^\]\r\n]*\][^\r\n]*\[/attach\]\z}i.match?(text)
      else false
      end
    end
  end
end
