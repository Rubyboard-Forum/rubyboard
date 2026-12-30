require "json"
require "strscan"

module BoardMove
  # Read-only archival evidence. Native SMF has one current post body, plus
  # report-time snapshots and, when enabled, a recycle board with old text.
  class SmfHistory
    MAX_JSON = 512 * 1024 - 512
    BATCH = 50
    ACTION_REFS = %w[member member_affected applicator starter report topic message board old_topic_id new_topic board_from board_to days].freeze
    ACTION_TEXT = %w[subject reason].freeze
    KNOWN_ACTIONS = %w[approve_topic unapprove_topic approve unapprove lock warning unlock sticky unsticky delete delete_member
      remove modify merge split move profile pruned news clearlog_moderate clearlog_admin add_warn_template modify_warn_template
      delete_warn_template ban ban_remove restore_topic restore_posts approve_attach remove_attach close_report ignore_report
      open_report unignore_report close_user_report ignore_user_report open_user_report unignore_user_report add_poll edit_poll
      lock_poll remove_poll reset_poll unlock_poll].freeze
    ACTION_DETAIL = {
      "delete_member" => "name", "add_warn_template" => "template", "modify_warn_template" => "template",
      "delete_warn_template" => "template", "approve_attach" => "filename", "remove_attach" => "filename"
    }.freeze
    BAN_TYPES = %w[user member ip_range main_ip hostname email].freeze

    def initialize(db, engine)
      raise Invalid, "Unsupported SMF history profile" unless %w[smf20 smf21].include?(engine)
      @db, @engine = db, engine
      @columns = {}
    end

    def read(issue:)
      @issue = issue
      @reports = {}
      reports { |row| yield row }
      reporter_notes { |row| yield row }
      staff_notes { |row| yield row }
      moderation { |row| yield row }
      post_states { |row| yield row }
    end

    private

    def reports
      table = "log_reported"
      names = %w[id_report id_msg id_topic id_board id_member membername subject body time_started time_updated num_reports closed ignore_all]
      each_native(table, "id_report", names) do |data|
        refs = report_references(data)
        @reports[data.fetch("id_report")] = refs
        yield record("report", table, data.fetch("id_report"), data["time_started"], data, refs)
      end
    end

    def reporter_notes
      table = "log_reported_comments"
      names = %w[id_comment id_report id_member membername comment time_sent]
      each_native(table, "id_comment", names) do |data|
        id = data.fetch("id_comment")
        refs = note_references(data["id_report"], id).merge("actor" => data["id_member"])
        yield record("report_note", table, id, data["time_sent"], data, refs)
      end
    end

    def staff_notes
      table = "log_comments"
      return unless available?(table, %w[id_comment comment_type])
      names = %w[id_comment id_member member_name comment_type id_recipient recipient_name log_time id_notice counter body]
      each_native(table, "id_comment", names, filter: "comment_type IN ('warning','reportc','modnote')") do |data|
        id = data.fetch("id_comment")
        case data["comment_type"]
        when "warning"
          refs = { "actor" => data["id_member"], "member" => data["id_recipient"] }
          if positive?(data["id_notice"]) && !BoardMove.preserve_smf_cases?
            @issue.call("history", id, "warning notification copy excluded; native notice ID retained")
          end
          yield record("warning", table, id, data["log_time"], data, refs)
        when "reportc"
          refs = note_references(data["id_notice"], id).merge("actor" => data["id_member"])
          yield record("report_note", table, id, data["log_time"], data, refs)
        when "modnote"
          yield record("moderation", table, id, data["log_time"], data, "actor" => data["id_member"])
        end
      end
    end

    def moderation
      table = "log_actions"
      return unless available?(table, %w[id_action id_log])
      names = %w[id_action id_log log_time id_member action id_board id_topic id_msg extra]
      each_native(table, "id_action", names, filter: "id_log=1", binary_extra: true) do |data|
        id = data.fetch("id_action")
        action = data["action"]
        if action.is_a?(String) && action.valid_encoding? && action.match?(/(?:\A|_)(?:pm|private_?messages?|personal_?messages?)(?:\z|_)|\A(?:reportpm|deletepm|sendpm)\z/i)
          @issue.call("history", id, "private-mail moderation entry excluded")
          next
        end
        unless action.is_a?(String) && action.valid_encoding? && /\A[a-zA-Z0-9_]{1,30}\z/.match?(action)
          data.delete("action")
          @issue.call("history", id, "invalid moderation action identifier omitted")
        end
        raw = data.delete("extra")
        binary = data.delete("binary_extra")
        extras = moderation_extras(raw, binary, action, id)
        actor = data["id_member"]
        # SMF 2.1 logs member_affected in id_member when that key exists.
        # In such a row only an explicit applicator identifies its performer.
        if @engine == "smf21" && positive?(extras["member_affected"])
          actor = extras["applicator"]
        end
        refs = {
          "actor" => actor,
          "member" => first_id(extras["member"], extras["member_affected"], extras["starter"]),
          "forum" => first_id(data["id_board"], extras["board"], extras["board_to"], extras["board_from"]),
          "topic" => first_id(data["id_topic"], extras["topic"], extras["old_topic_id"]),
          "post" => first_id(data["id_msg"], extras["message"])
        }
        yield record("moderation", table, id, data["log_time"], data.merge(extras), refs)
      end
    end

    def moderation_extras(raw, binary, action, id)
      return {} if raw.nil? || raw.empty?
      unless KNOWN_ACTIONS.include?(action)
        @issue.call("history", id, "unrecognised moderation action; extra details omitted")
        return {}
      end
      php = raw.start_with?("a:")
      decoded = php ? PhpScalars.new(binary || raw.b).read : JSON.parse(raw, max_nesting: 6, allow_duplicate_key: false)
      decoded = {} if decoded == []
      raise ArgumentError unless decoded.is_a?(Hash)
      safe = {}
      decoded.each do |key, value|
        key = key.dup.force_encoding(Encoding::UTF_8) if key.is_a?(String)
        next unless key.is_a?(String) && key.valid_encoding? && key.ascii_only?
        selected = if ACTION_REFS.include?(key)
          numeric(value)
        elsif ACTION_TEXT.include?(key) || ACTION_DETAIL[action] == key
          extra_text(value, php)
        elsif %w[new remove].include?(key) && %w[ban ban_remove].include?(action)
          value if [0, 1, true, false].include?(value)
        elsif key == "type" && %w[ban ban_remove].include?(action)
          value if BAN_TYPES.include?(value)
        end
        safe[key] = selected unless selected.nil?
      end
      if safe.size < decoded.size
        @issue.call("history", id, "unsupported or sensitive moderation log details omitted")
      end
      safe
    rescue ArgumentError, JSON::ParserError
      @issue.call("history", id, "unrecognised moderation log details omitted")
      {}
    end

    def extra_text(value, php)
      return unless value.is_a?(String)
      return value unless php
      charset = @extra_charset ||= @db.query(<<~SQL).rows.dig(0, 0)
        SELECT CHARACTER_SET_NAME FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}log_actions' AND column_name='extra'
      SQL
      if %w[utf8 utf8mb3 utf8mb4].include?(charset)
        value.dup.force_encoding(Encoding::UTF_8)
      elsif charset&.match?(/\A[a-zA-Z0-9_]+\z/)
        @db.query("SELECT CONVERT(CONVERT(X'#{value.unpack1('H*')}' USING #{charset}) USING utf8mb4)").rows.dig(0, 0)
      end
    end

    def numeric(value)
      return value if value.is_a?(Integer) && value.between?(0, 2**63 - 1)
      return unless value.is_a?(String) && value.ascii_only? && /\A\d{1,19}\z/.match?(value)
      number = Integer(value, 10)
      number if number <= 2**63 - 1
    end

    def post_states
      return unless available?("messages", %w[id_msg id_topic id_board id_member poster_time approved body]) &&
        available?("topics", %w[id_topic id_board approved]) && available?("boards", %w[id_board])
      msg_columns = columns("messages")
      topic_columns = columns("topics")
      fields = %w[id_msg id_topic id_board id_member poster_time subject poster_name approved icon modified_time modified_name modified_reason body] & msg_columns
      select = fields.map { |field| field == "body" ? "CASE WHEN OCTET_LENGTH(m.body)<=#{MAX_JSON} THEN m.body END" : "m.`#{field}`" }
      select << "OCTET_LENGTH(m.body)" << "t.approved"
      extra = %w[id_previous_board id_previous_topic] & topic_columns
      select.concat(extra.map { |field| "t.`#{field}`" })
      joins = "JOIN {prefix}topics t ON t.id_topic=m.id_topic AND t.id_board=m.id_board JOIN {prefix}boards b ON b.id_board=m.id_board"
      filters = []
      if topic_columns.include?("id_first_msg")
        joins += " JOIN {prefix}messages first ON first.id_msg=t.id_first_msg AND first.id_topic=t.id_topic AND first.id_board=t.id_board"
        filters << "first.icon<>'moved'" if msg_columns.include?("icon")
      end
      filters << "t.id_redirect_topic=0" if topic_columns.include?("id_redirect_topic")
      filters << "m.icon<>'moved'" if msg_columns.include?("icon")
      recycle = recycle_board
      removed = if recycle
        evidence = extra.map { |field| "t.#{field}>0" }
        evidence << "m.icon='recycled'" if msg_columns.include?("icon")
        "(m.id_board=#{recycle} AND (#{evidence.join(' OR ')}))" unless evidence.empty?
      end
      states = ["m.approved=0", "t.approved=0", removed].compact
      filters << "(#{states.join(' OR ')})"
      after = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT #{select.join(',')} FROM {prefix}messages m #{joins}
          WHERE m.id_msg>#{after} AND #{filters.join(' AND ')} ORDER BY m.id_msg LIMIT #{BATCH}
        SQL
        break if rows.empty?
        rows.each do |values|
          data = fields.zip(values.first(fields.length)).to_h
          size, approval, *previous = values.drop(fields.length)
          data["topic_approved"] = approval
          data.merge!(extra.zip(previous).to_h)
          id = data.fetch("id_msg")
          if size && size > MAX_JSON
            @issue.call("history", id, "oversized archived post body omitted")
          end
          recycled = recycle == data["id_board"] && (positive?(data["id_previous_board"]) || positive?(data["id_previous_topic"]) || data["icon"] == "recycled")
          kind = recycled ? "removed" : "pending"
          forum = recycled ? first_id(data["id_previous_board"], data["id_board"]) : data["id_board"]
          topic = recycled ? first_id(data["id_previous_topic"], data["id_topic"]) : data["id_topic"]
          refs = { "member" => data["id_member"], "forum" => forum, "topic" => topic, "post" => id }
          yield record(kind, "messages", id, data["poster_time"], data, refs)
        end
        after = rows.last.first
      end
    end

    def recycle_board
      return unless columns("settings").include?("variable") && columns("settings").include?("value")
      configured = @db.query("SELECT value FROM {prefix}settings WHERE variable='recycle_board'").rows.dig(0, 0)
      board = numeric(configured)
      board if positive?(board)
    end

    def report_references(data)
      { "member" => data["id_member"], "forum" => data["id_board"], "topic" => data["id_topic"], "post" => data["id_msg"] }
    end

    def note_references(report_id, id)
      @reports.fetch(report_id) do
        @issue.call("history", id, "related report is unavailable; native reference retained")
        {}
      end
    end

    def first_id(*values) = values.find { |value| positive?(value) }
    def positive?(value) = value.is_a?(Integer) && value.between?(1, 2**63 - 1)

    def columns(table)
      @columns[table] ||= if @db.table_names.include?(table)
        @db.query("SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.flatten
      else
        []
      end
    end

    def available?(table, required)
      cols = columns(table)
      return false if cols.empty?
      return true if (required - cols).empty?
      @issue.call("history", nil, "incomplete native history table; unsupported records omitted")
      false
    end

    def each_native(table, key, names, filter: nil, binary_extra: false)
      return unless available?(table, [key])
      fields = names & columns(table)
      expressions = fields.map do |field|
        field == "body" ? "CASE WHEN OCTET_LENGTH(`body`)<=#{MAX_JSON} THEN `body` END" : "`#{field}`"
      end
      has_body = fields.include?("body")
      expressions << "OCTET_LENGTH(`body`)" if has_body
      has_extra = binary_extra && fields.include?("extra")
      expressions << "CAST(`extra` AS BINARY)" if has_extra
      after = 0
      loop do
        rows = @db.query("SELECT #{expressions.join(',')} FROM {prefix}#{table} WHERE `#{key}`>#{after}#{" AND #{filter}" if filter} ORDER BY `#{key}` LIMIT #{BATCH}").rows
        break if rows.empty?
        rows.each do |values|
          data = fields.zip(values.first(fields.length)).to_h
          if has_body && values[fields.length].to_i > MAX_JSON
            @issue.call("history", data.fetch(key), "oversized historical body omitted")
          end
          data["binary_extra"] = values.last if has_extra
          yield data
        end
        after = rows.last.first
      end
    end

    def record(kind, table, id, time, data, refs)
      invalid = data.select { |_, value| value.is_a?(String) && (!value.valid_encoding? || value.include?("\0")) }
      unless invalid.empty?
        data = data.except(*invalid.keys)
        @issue.call("history", id, "invalid historical text omitted")
      end
      row = { "kind" => kind, "table" => table, "id" => id,
        "time" => (time.is_a?(Integer) && time.between?(0, 4_294_967_295) ? time : 0), "data" => data }
      row.merge!(refs.select { |_, value| positive?(value) })
      if JSON.generate(row).bytesize > MAX_JSON
        # Keep structured evidence and any other smaller fields verbatim.
        # Truncation would change the historical text.
        data.select { |_, value| value.is_a?(String) }.sort_by { |_, value| -JSON.generate(value).bytesize }.each do |key, _|
          data.delete(key)
          break if JSON.generate(row).bytesize <= MAX_JSON
        end
        @issue.call("history", id, "oversized historical text omitted")
      end
      row
    end

    # Bounded parser for native PHP serialize() scalar arrays. Strings are
    # counted in original database bytes. Objects, references and arbitrary
    # expressions are never deserialised or executed.
    class PhpScalars
      def initialize(bytes)
        raise ArgumentError unless bytes.is_a?(String) && bytes.bytesize <= 65_535
        @scanner = StringScanner.new(bytes.b)
      end

      def read
        value = parse(0)
        raise ArgumentError unless value.is_a?(Hash) && @scanner.eos?
        value
      end

      private

      def parse(depth)
        raise ArgumentError if depth > 4
        if @scanner.scan(/a:(\d{1,4}):\{/)
          count = Integer(@scanner[1], 10)
          raise ArgumentError if count > 256
          pairs = {}
          count.times do
            key = parse(depth + 1)
            raise ArgumentError unless (key.is_a?(Integer) || key.is_a?(String)) && !pairs.key?(key)
            pairs[key] = parse(depth + 1)
          end
          raise ArgumentError unless @scanner.scan(/\}/)
          pairs
        elsif @scanner.scan(/s:(\d{1,5}):"/)
          length = Integer(@scanner[1], 10)
          string = @scanner.string.byteslice(@scanner.pos, length)
          raise ArgumentError unless string && string.bytesize == length
          @scanner.pos += length
          raise ArgumentError unless @scanner.scan(/";/)
          string
        elsif @scanner.scan(/i:(-?\d{1,19});/)
          Integer(@scanner[1], 10)
        elsif @scanner.scan(/b:([01]);/)
          @scanner[1] == "1"
        elsif @scanner.scan(/N;/)
          nil
        elsif @scanner.scan(/d:(?:-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|NAN|-?INF);/)
          :unsupported
        else
          raise ArgumentError
        end
      end
    end
  end
end
