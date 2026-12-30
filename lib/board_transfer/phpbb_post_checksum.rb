require "digest/md5"

module BoardTransfer
  # phpBB stores the checksum of escaped editor input before BBCode parsing.
  # The body supplied by our writers is the corresponding editable text, with
  # any generated native attachment tokens in place, never an old checksum.
  class PhpbbPostChecksum
    ENTITIES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;" }.freeze

    def initialize(db, engine)
      @db, @engine = db, engine
    end

    def fields(text)
      return {} unless available?
      { post_checksum: self.class.calculate(@engine, text) }
    end

    def self.calculate(engine, text)
      normalized = text.gsub(/\r\n?/, "\n").delete("\0")
      normalized = normalized.delete("\uFEFF") if %w[phpbb32 phpbb33].include?(engine)
      # PHP trim's default set includes VT, but not FF or Unicode whitespace.
      normalized = normalized.sub(/\A[ \t\n\r\v]+/, "").sub(/[ \t\n\r\v]+\z/, "")
      escaped = normalized.gsub(/[&<>"]/, ENTITIES)
      nfc = escaped.unicode_normalize(:nfc)
      if %w[phpbb30 phpbb31].include?(engine)
        # 3.0 and the fallback normalizer in 3.1 use old Unicode tables.
        # Avoid asserting a digest when a newer character could affect
        # canonical composition, or a noncharacter receives different
        # treatment depending on the installed PHP Unicode normalizer.
        return "" if escaped.match?(/[\uFFFE\uFFFF]/) ||
          (escaped.match?(/[^\p{Age=5.0}]/) && (escaped.match?(/\p{M}/) || escaped != nfc))
      end
      Digest::MD5.hexdigest(nfc)
    end

    private

    def available?
      return @available if defined?(@available)
      column = @db.query(<<~SQL).rows.first
        SELECT DATA_TYPE, CHARACTER_MAXIMUM_LENGTH FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}posts' AND column_name='post_checksum'
      SQL
      @available = !column.nil?
      if @available && !(%w[char varchar binary varbinary].include?(column[0]) && column[1] == 32)
        raise Invalid, "Unsupported phpBB post checksum column"
      end
      @available
    end
  end
end
