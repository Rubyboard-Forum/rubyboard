require "cgi"
require "strscan"

module BoardMove
  # phpBB 3.2/3.3 stores real quote targets in s9e QUOTE nodes. The editor
  # opening text alone is insufficient: it can also be quoted or typed as
  # literal text. Only return positions backed by a balanced native node.
  class PhpbbQuoteLinks
    XML_NAME = /[A-Za-z_][A-Za-z0-9_.:-]*/
    XML_ATTR = /[ \t\r\n]+(#{XML_NAME})[ \t\r\n]*=[ \t\r\n]*(?:"([^"<]*)"|'([^'<]*)')/
    XML_OPEN = /<(#{XML_NAME})((?:[ \t\r\n]+#{XML_NAME}[ \t\r\n]*=[ \t\r\n]*(?:"[^"<]*"|'[^'<]*'))*)[ \t\r\n]*(\/?)>/
    XML_CLOSE = /<\/(#{XML_NAME})[ \t\r\n]*>/
    QUOTE_CLOSER = %r{\A<e>(?i:\[/quote\])</e>\z}
    PROTECTED = %w[CODE PHP PRE NOPARSE NOBBC URL s e i].freeze
    HEADER_KEYS = %w[author post_id time user_id].freeze

    def initialize(db, engine)
      raise Invalid, "Unsupported phpBB quote link profile" unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
      @db, @engine = db, engine
    end

    def read(post_id:, text:, issue:)
      return [] unless %w[phpbb32 phpbb33].include?(@engine)
      return [] unless text.is_a?(String) && text.valid_encoding? && text.match?(/\[quote/i)
      unless available_schema?
        issue.call("quote_ref", post_id, "Native phpBB quote metadata unavailable") if text.match?(/post_id=/i)
        return []
      end

      raw, uid = @db.query("SELECT post_text,bbcode_uid FROM {prefix}posts WHERE post_id=#{Integer(post_id)}").rows.first
      return [] unless raw.is_a?(String) && raw.valid_encoding? && raw.start_with?("<r>", "<r ") && raw.match?(/<QUOTE[ >]/)
      tokens, unresolved = quote_tokens(raw)
      unresolved = true if tokens.reject! { |_, _, target| target == post_id }
      if tokens.empty?
        report_unresolved(issue, post_id) if unresolved
        return []
      end

      normalized = +""
      cursor = 0
      links = tokens.sort.map do |start, length, target|
        normalized << normalize(raw.byteslice(cursor, start - cursor), uid)
        offset = normalized.bytesize
        normalized << normalize(raw.byteslice(start, length), uid)
        cursor = start + length
        [offset, target]
      end
      normalized << normalize(raw.byteslice(cursor..), uid)
      unless normalized == text
        report_unresolved(issue, post_id)
        return []
      end
      report_unresolved(issue, post_id) if unresolved
      links
    end

    private

    def available_schema?
      return @available_schema if defined?(@available_schema)
      @available_schema = @db.table_names.include?("posts") && begin
        columns = @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}posts'").rows.flatten
        (%w[post_id post_text bbcode_uid] - columns).empty?
      end
    end

    def quote_tokens(raw)
      scanner = StringScanner.new(raw)
      stack, tokens = [], []
      root = nil
      unresolved = false
      until scanner.eos?
        start = scanner.pos
        if scanner.scan(XML_OPEN)
          name, attributes, closed = scanner[1], scanner[2], scanner[3] == "/"
          if stack.empty?
            return [[], true] if root || name != "r" || closed
            root = name
          end
          token = nil
          if name == "QUOTE"
            attrs = attributes.scan(XML_ATTR).map { |key, double, single| [key, CGI.unescapeHTML(double || single)] }
            # Only stock post quote attributes are portable. A quote may
            # instead identify a private message, or supply an external URL.
            if attrs.any? { |key, _| %w[post_id msg_id].include?(key) }
              if !closed && (stack.map(&:first) & PROTECTED).empty? && attrs.map(&:first).uniq.size == attrs.size
                token = quote_header(scanner, attrs.to_h)
              end
              unresolved = true unless token
            end
          end
          stack << [name, token] unless closed
          return [[], true] if stack.size > 256
        elsif scanner.scan(XML_CLOSE)
          return [[], true] if stack.empty?
          name, token = stack.pop
          return [[], true] unless name == scanner[1]
          if token
            # A validated opener must also have the original closing
            # delimiter immediately before the matching native QUOTE end.
            closer = raw.byteslice(start - 15, 15) if start >= 15
            if closer&.valid_encoding? && QUOTE_CLOSER.match?(closer)
              tokens << token
            else
              unresolved = true
            end
          end
        elsif scanner.scan(/[^<]+/)
          return [[], true] if stack.empty?
        else
          return [[], true]
        end
      end
      root && stack.empty? ? [tokens, unresolved] : [[], true]
    end

    def quote_header(scanner, attrs)
      return unless (attrs.keys - HEADER_KEYS).empty? && positive?(attrs["post_id"])
      author = attrs["author"].to_s
      return if author.strip.empty? || author.match?(/[\[\][:cntrl:]]/)
      start = scanner.pos + 3 # <s>
      return unless scanner.scan(/<s>([^<\r\n]{1,8192})<\/s>/)

      raw = scanner[1]
      header = opening_attributes(CGI.unescapeHTML(raw))
      return unless header == attrs
      [start, raw.bytesize, attrs.fetch("post_id").to_i]
    end

    # Stock generate_quote emits an unquoted author with no spaces or a
    # single-/double-quoted escaped author. Numeric attributes may be typed
    # in any order. Require the editor header to match the actual XML data.
    def opening_attributes(header)
      scanner = StringScanner.new(header)
      return unless scanner.scan(/\[quote(?=[= \t\]])/i)
      attrs = {}
      if scanner.scan(/=/)
        value = attribute_value(scanner)
        return unless value
        attrs["author"] = value
      end
      while scanner.scan(/[ \t]+/)
        break if scanner.check(/\]/)
        name = scanner.scan(/[a-z_]+/i)&.downcase
        return unless HEADER_KEYS.include?(name) && !attrs.key?(name) && scanner.scan(/=/)
        value = attribute_value(scanner)
        return unless value
        attrs[name] = value
      end
      return unless scanner.scan(/\]/) && scanner.eos?
      return unless positive?(attrs["post_id"])
      return unless %w[time user_id].all? { |key| !attrs.key?(key) || /\A(?:0|[1-9]\d{0,18})\z/.match?(attrs[key]) }
      attrs
    end

    def attribute_value(scanner)
      if (value = scanner.scan(/"(?:\\[\\"]|[^"\\\r\n])*"/))
        value[1...-1].gsub(/\\([\\"])/, '\1')
      elsif (value = scanner.scan(/'(?:\\[\\']|[^'\\\r\n])*'/))
        value[1...-1].gsub(/\\([\\'])/, '\1')
      else
        scanner.scan(/[^\s\[\]"'\\]+/)
      end
    end

    def positive?(value)
      value.is_a?(String) && /\A[1-9]\d{0,18}\z/.match?(value) && value.to_i < 2**63
    end

    def normalize(text, uid)
      result = text.gsub(/<br\s*\/?>\n?/i, "\n").gsub(/<[^<>]*>/, "")
      result = result.gsub(":#{uid}]", "]") if uid && !uid.empty?
      CGI.unescapeHTML(result)
    end

    def report_unresolved(issue, post_id)
      issue.call("quote_ref", post_id, "Unresolved phpBB quote reference retained as text")
    end
  end
end
