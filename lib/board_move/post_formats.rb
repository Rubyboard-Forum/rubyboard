require "digest"
require_relative "legacy_markup"
require_relative "post_rendering"

module BoardMove
  # The same bytes mean different things in plain text, Markdown and BBCode.
  # Native discussions have no RubyBoard editor mode. A verified original
  # wins over the heuristic used for first-time native imports.
  class PostFormats
    MODES = %w[plain markdown bbcode].freeze
    CLOSING_TAG = %r{\[/(?:b|u|s|i|quote|code|list|spoiler|url)\]}i

    attr_reader :rendering

    def initialize(engine)
      @engine = engine
      @originals = {}
      @rendering = {}
    end

    def add(row)
      post, format, digest = row.values_at("post", "markup", "body_sha256")
      unless ENGINES.include?(@engine) && row.keys.sort == %w[body_sha256 markup post type] &&
          HistoryRecord.id?(post) && MODES.include?(format) && digest.is_a?(String) && /\A[a-f0-9]{64}\z/.match?(digest)
        raise Invalid, "Invalid original post format"
      end
      raise Invalid, "Repeated original post format" if @originals.key?(post)

      @originals[post] = [format.dup.freeze, digest.dup.freeze].freeze
    end

    def original(id) = @originals[id]&.first

    def add_rendering(row)
      id = row["post"]
      unless row.keys.sort == %w[post source type] && HistoryRecord.id?(id) && row["type"] == PostRendering::KIND
        raise Invalid, "Invalid post rendering record"
      end
      raise Invalid, "Repeated rendering settings" if rendering.key?(id)
      settings = PostRendering.validate!(row["source"])
      rendering[id] = settings
    end

    # Authenticated editor mode takes precedence on return. A first-time
    # native import must leave disabled BBCode and quote headers literal.
    def mode(id)
      original(id) || ("plain" if rendering.key?(id) && PostRendering.literal?(rendering[id]))
    end

    def render_flags(id)
      source = rendering[id]
      source ? PostRendering.switches(source).merge("render_source" => source) : {}
    end

    # Check every referenced post, including rows before a resumed import's
    # checkpoint. No post text needs to stay in memory between passes.
    def verify!(reader, expected_digest)
      return if @originals.empty? && rendering.empty?
      pending = @originals.dup
      switches = rendering.dup
      reader.each do |row|
        next unless row["type"] == "post"
        id = row.fetch("id")
        if rendering.key?(id)
          raise Invalid, "Duplicate post for rendering settings" unless switches.delete(id)
          raise Invalid, "Post settings need an explicit editor mode" if @engine == "rubyboard" && !row.key?("markup")
        end
        next unless @originals.key?(id)
        saved = pending.delete(row.fetch("id"))
        unless saved && saved.last == Digest::SHA256.hexdigest(BoardTransfer.original_body(row))
          raise Invalid, "Original post format does not match discussion text"
        end
      end
      raise Invalid, "Missing post for rendering settings" unless switches.empty?
      rendering.freeze
      raise Invalid, "Missing post for original format" unless pending.empty?
      raise Invalid, "Discussion file changed" unless reader.digest == expected_digest
    end

    def attributes(row)
      text = BoardTransfer.original_body(row)
      if @engine == "rubyboard"
        format = row.fetch("markup", "plain")
        raise Invalid, "Unknown post format" unless MODES.include?(format)
      else
        format = mode(row.fetch("id"))
        unless format
          text = LegacyMarkup.normalize(text, @engine)
          format = text.match?(CLOSING_TAG) ? "bbcode" : "plain"
        end
      end
      { "body" => text, "markup" => format }
    end
  end
end
