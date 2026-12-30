require "cgi"

module BoardMove
  # SMF 2.0 has no reason column. SMF display names are freely editable and
  # cannot establish the exact member who performed an old edit.
  class NativeEditFields
    attr_reader :table, :post_key, :created, :time, :editor, :count, :reason

    def initialize(db, engine)
      @db, @engine = db, engine
      @table, @post_key, @created, @time, @editor, @count, @reason = if phpbb?
        %w[posts post_id post_time post_edit_time post_edit_user post_edit_count post_edit_reason]
      elsif smf?
        ["messages", "id_msg", "poster_time", "modified_time", "modified_name", nil, "modified_reason"]
      else
        ["posts", "pid", "dateline", "edittime", "edituid", nil, "editreason"]
      end
    end

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")

    def has?(field)
      field && columns.key?(field)
    end

    def column_or(field, default)
      has?(field) ? field : default
    end

    def decode(text)
      @engine == "mybb18" ? text : CGI.unescapeHTML(text)
    end

    def encode_reason(text)
      return unless has?(reason)
      value = @engine == "mybb18" ? text : CGI.escapeHTML(text)
      limit, charset = columns.fetch(reason)
      return unless limit && value.length <= limit.to_i && representable?(value, charset)

      value
    end

    private

    def columns
      @columns ||= @db.query(<<~SQL).rows.to_h { |name, limit, charset| [name, [limit, charset]] }
        SELECT column_name,character_maximum_length,character_set_name FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
    end

    def representable?(text, charset)
      return true if charset == "utf8mb4"
      return text.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      return false unless charset&.match?(/\A[a-zA-Z0-9_]+\z/)

      converted = @db.query("SELECT CONVERT(CONVERT(CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) USING #{charset}) USING utf8mb4)").rows.dig(0, 0)
      converted == text
    end
  end
end
