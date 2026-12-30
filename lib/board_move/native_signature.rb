require "cgi"

module BoardMove
  # Native signatures are run through display-time formatters even for imported
  # accounts. Accept a conservative plain-text subset and never write rich text
  # or invoke the native parser on untrusted markup.
  class NativeSignature
    MAX_BYTES = 65_535
    # Look around delimiters rather than searching from the start of long,
    # unbroken words. Each alternative performs a bounded amount of work at
    # each input position.
    URL = %r{(?:(?<=[a-z0-9+.-]):\S|//\S|@[\p{L}\p{M}\p{N}-]|(?<=[\p{L}\p{M}\p{N}-])\.[\p{L}\p{M}]|(?:www|ftp)\.\S|\b(?:\d{1,3}\.){3}\d{1,3}\b)}i
    SMILEY = %r{(?:[:;=][-^']?[)(DPpOo/\\|*]|[B8]-?\)|:\w+:)}

    def initialize(db, engine)
      @db, @engine = db, engine
    end

    def encode(text)
      return ["", nil] if text.nil? || text == ""
      return omitted("invalid signature text") unless text.is_a?(String) && text.valid_encoding?
      return omitted("signature exceeds portable byte limit") if text.bytesize > MAX_BYTES
      return omitted("signature exceeds destination signature limits") unless fits_policy?(text)
      return omitted("signature contains markup, control text or an auto-link") if unsafe?(text)
      return omitted("destination custom MyCode prevents safe signature transfer") if custom_mycode?
      return omitted("signature contains a native smiley code") if smiley?(text)

      encoded = mybb? ? text : CGI.escapeHTML(text)
      return omitted("signature cannot be represented in destination column") unless fits_column?(encoded)

      [encoded, nil]
    end

    private

    def omitted(reason) = ["", "#{reason}; omitted"]
    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")
    def mybb? = @engine == "mybb18"

    def unsafe?(text)
      # Bracket syntax and entities could be interpreted by native markup
      # parsers. Bare domains and URI/email syntax can become hyperlinks in
      # SMF/MyBB. A normal ampersand followed by a space is harmless.
      text.delete("\n\t").match?(/\p{C}/) || text.match?(/[<>\[\]]|&[A-Za-z0-9#]|(?:\A|\n)[ \t]*\/(?:me|slap)[ \t]/i) ||
        text.match?(URL) || text.match?(SMILEY)
    end

    def smiley?(text)
      @smileys ||= begin
        table = smf? ? "smileys" : "smilies"
        field = mybb? ? "find" : "code"
        if @db.table_names.include?(table)
          @db.query("SELECT `#{field}` FROM {prefix}#{table}").rows.flatten.flat_map { |code| code.to_s.split("\n") }
            .flat_map { |code| [code.downcase, CGI.unescapeHTML(code).downcase] }.reject(&:empty?).uniq
        else
          []
        end
      end
      lower = text.downcase
      escaped = CGI.escapeHTML(text).downcase
      @smileys.any? { |code| lower.include?(code) || escaped.include?(code) }
    end

    def custom_mycode?
      return false unless mybb?
      return @custom_mycode if defined?(@custom_mycode)

      @custom_mycode = @db.table_names.include?("mycode") && @db.query("SELECT 1 FROM {prefix}mycode WHERE active=1 LIMIT 1").rows.any?
    end

    def fits_policy?(text)
      @policy ||= if phpbb?
        [limit(setting("config", "config_name", "config_value", "max_sig_chars", "255"), 255), 0]
      elsif smf?
        values = setting("settings", "variable", "value", "signature_settings", "1,300,0:").split(":", 2).first.split(",")
        [limit(values[1], 300), limit(values[2], 0)]
      else
        [limit(setting("settings", "name", "value", "siglength", "255"), 255), 0]
      end
      length, lines = @policy
      chars = mybb? ? text.gsub(/[ \t\n]/, "").length : text.length
      (length <= 0 || chars <= length) && (lines <= 0 || text.count("\n") + 1 <= lines)
    end

    def limit(value, fallback)
      number = Integer(value, exception: false)
      number && number >= 0 ? number : fallback
    end

    def setting(table, key, field, name, fallback)
      return fallback unless @db.table_names.include?(table)

      @db.query("SELECT `#{field}` FROM {prefix}#{table} WHERE `#{key}`='#{name}' LIMIT 1").rows.dig(0, 0).to_s.then { |value| value.empty? ? fallback : value }
    end

    def fits_column?(text)
      @column ||= begin
        table = smf? ? "members" : "users"
        field = phpbb? ? "user_sig" : "signature"
        @db.query("SELECT CHARACTER_MAXIMUM_LENGTH, CHARACTER_OCTET_LENGTH, CHARACTER_SET_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND column_name='#{field}'").rows.first || []
      end
      length, bytes, charset = @column
      return false unless length && bytes && charset
      return false if text.length > length.to_i || text.bytesize > [bytes.to_i, MAX_BYTES].min
      return true if charset == "utf8mb4"
      return text.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      return false unless charset.match?(/\A[a-zA-Z0-9_]+\z/)

      encoded, returned = @db.query("SELECT OCTET_LENGTH(CONVERT(CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) USING #{charset})), CONVERT(CONVERT(CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) USING #{charset}) USING utf8mb4)").rows.first
      returned == text && encoded <= bytes.to_i
    end
  end
end
