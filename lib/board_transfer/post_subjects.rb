require "cgi"

module BoardTransfer
  # Native editors impose shorter limits on new posts than the tables
  # impose on migrated ones. Size the actual stored text, including any
  # entities, and check last-post caches separately from the posts table.
  class PostSubjects
    PHPBB = { topic: %w[topics topic_title], post: %w[posts post_subject],
      topic_last: %w[topics topic_last_post_subject], forum_last: %w[forums forum_last_post_subject] }.freeze
    MYBB = { topic: %w[threads subject], post: %w[posts subject], forum_last: %w[forums lastpostsubject] }.freeze
    SMF = { post: %w[messages subject] }.freeze

    def initialize(db, engine)
      @db, @engine = db, engine
      @fields = if engine == "mybb18"
        MYBB
      elsif engine.start_with?("smf")
        SMF
      else
        PHPBB
      end
      @limits = {}
    end

    def store(field, value, id)
      table, column = @fields.fetch(field)
      length, bytes, charset = @limits[field] ||= limits(table, column)
      # MyBB stores raw subjects. SMF and phpBB use htmlspecialchars
      # with ENT_COMPAT, which encodes double quotes but not apostrophes.
      text = value
      unless @engine == "mybb18"
        text = CGI.escapeHTML(value).gsub("&#39;", "'")
        if charset != "utf8mb4"
          text = text.gsub(/[\u{10000}-\u{10ffff}]/u) { |char| "&##{char.ord};" }
        end
      end
      unless text.length <= length && fits?(text, bytes, charset)
        row = field == :topic ? "topic" : "post"
        raise Invalid, "Review the subject for #{row} #{id} before exporting again. It cannot fit #{@engine} #{table}.#{column} (#{length} stored characters, #{charset})"
      end
      text
    end

    private

    def limits(table, column)
      limits = @db.query(<<~SQL).rows.first
        SELECT character_maximum_length,character_octet_length,character_set_name
        FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}#{table}' AND column_name='#{column}'
        AND data_type IN ('varchar','text','tinytext','mediumtext','longtext')
      SQL
      unless limits && limits[2].to_s.match?(/\A[a-z0-9_]+\z/)
        raise Invalid, "Check destination subject column #{table}.#{column}"
      end
      limits
    end

    def fits?(text, bytes, charset)
      return text.bytesize <= bytes if text.ascii_only? || charset == "utf8mb4"
      if %w[utf8 utf8mb3].include?(charset)
        return text.bytesize <= bytes && !text.match?(/[\u{10000}-\u{10ffff}]/u)
      end
      converted = "CONVERT(CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) USING #{charset})"
      value, size = @db.query("SELECT CONVERT(#{converted} USING utf8mb4), OCTET_LENGTH(#{converted})").rows.first
      value == text && size <= bytes
    end
  end
end
