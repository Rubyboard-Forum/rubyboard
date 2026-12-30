require "json"
require "set"
require "strscan"

module BoardMove
  # Read stock phpBB moderation evidence without importing live sanctions,
  # administering the original board, or interpreting PHP data as code.
  class PhpbbHistory
    MAX_BYTES = 512 * 1024
    MAX_ID = 2**63 - 1
    MAX_TIME = 4_294_967_295
    LOG_FIELDS = %w[log_id log_type user_id forum_id topic_id post_id reportee_id log_time log_operation log_data].freeze
    WARNING_FIELDS = %w[warning_id user_id post_id log_id warning_time].freeze
    REPORT_FIELDS = %w[report_id reason_id post_id pm_id user_id user_notify report_closed report_time report_text
      reported_post_text reported_post_uid reported_post_bitfield reported_post_enable_bbcode
      reported_post_enable_smilies reported_post_enable_magic_url].freeze
    POST_FIELDS = %w[post_id topic_id forum_id poster_id post_time post_username post_approved post_visibility
      post_subject post_text bbcode_uid bbcode_bitfield enable_bbcode enable_smilies enable_magic_url post_attachment
      post_delete_time post_delete_reason post_delete_user post_edit_time post_edit_reason post_edit_user post_edit_count].freeze
    TEXT_FIELDS = %w[log_operation log_data report_text reported_post_text reported_post_uid reported_post_bitfield
      reason_title reason_description post_username post_subject post_text bbcode_uid bbcode_bitfield post_delete_reason
      post_edit_reason topic_delete_reason].freeze
    CONTEXT_FIELDS = %w[post_id forum_id topic_id poster_id].freeze
    # Only stock operations whose argument positions are known. nil means a
    # sensitive target (IP or email address), never part of the archive.
    OPERATIONS = {
      "LOG_LOCK" => %w[topic_title], "LOG_UNLOCK" => %w[topic_title],
      "LOG_LOCK_POST" => %w[post_subject], "LOG_UNLOCK_POST" => %w[post_subject],
      "LOG_USER_LOCK" => %w[topic_title], "LOG_USER_UNLOCK" => %w[topic_title],
      "LOG_BUMP_TOPIC" => %w[topic_title], "LOG_TOPIC_TYPE_CHANGED" => %w[topic_title],
      "LOG_TOPIC_RESYNC" => %w[topic_title], "LOG_FORK" => %w[source_forum_name],
      "LOG_MOVE" => %w[source_forum_name destination_forum_name], "LOG_MOVED_TOPIC" => %w[topic_title],
      "LOG_SPLIT_SOURCE" => %w[topic_title], "LOG_SPLIT_DESTINATION" => %w[topic_title],
      "LOG_MERGE" => %w[topic_title], "LOG_DELETE_SHADOW_TOPIC" => %w[topic_title],
      "LOG_DELETE_POST" => %w[post_subject author_name reason], "LOG_SOFTDELETE_POST" => %w[post_subject author_name reason],
      "LOG_DELETE_TOPIC" => %w[topic_title author_name reason], "LOG_SOFTDELETE_TOPIC" => %w[topic_title author_name reason],
      "LOG_RESTORE_TOPIC" => %w[topic_title author_name], "LOG_RESTORE_POST" => %w[post_subject author_name],
      "LOG_POST_RESTORED" => %w[post_subject], "LOG_TOPIC_RESTORED" => %w[topic_title],
      "LOG_POST_APPROVED" => %w[post_subject], "LOG_TOPIC_APPROVED" => %w[topic_title], "LOG_APPROVE_TOPIC" => %w[topic_title],
      "LOG_POST_DISAPPROVED" => %w[post_subject reason author_name], "LOG_TOPIC_DISAPPROVED" => %w[topic_title reason author_name],
      "LOG_POST_EDITED" => %w[post_subject author_name reason], "LOG_MCP_CHANGE_POSTER" => %w[topic_title from_username to_username],
      "LOG_REPORT_CLOSED" => %w[post_subject], "LOG_REPORT_DELETED" => %w[post_subject],
      "LOG_USER_WARNING" => %w[username], "LOG_USER_FEEDBACK" => %w[username],
      "LOG_USER_GENERAL" => %w[note], "LOG_USER_WARNING_BODY" => %w[reason],
      "LOG_CLEAR_USER" => %w[username], "LOG_USER_MOVE_POSTS_USER" => %w[destination_forum_name],
      "LOG_BAN_USER" => %w[reason usernames], "LOG_BAN_EXCLUDE_USER" => %w[reason usernames], "LOG_UNBAN_USER" => %w[usernames],
      "LOG_BAN_IP" => ["reason", nil], "LOG_BAN_EXCLUDE_IP" => ["reason", nil], "LOG_UNBAN_IP" => [nil],
      "LOG_BAN_EMAIL" => ["reason", nil], "LOG_BAN_EXCLUDE_EMAIL" => ["reason", nil], "LOG_UNBAN_EMAIL" => [nil]
    }.freeze
    USER_OPERATIONS = %w[LOG_USER_GENERAL LOG_USER_WARNING_BODY LOG_CLEAR_USER LOG_USER_MOVE_POSTS_USER
      LOG_BAN_USER LOG_BAN_EXCLUDE_USER LOG_UNBAN_USER LOG_BAN_IP LOG_BAN_EXCLUDE_IP LOG_UNBAN_IP
      LOG_BAN_EMAIL LOG_BAN_EXCLUDE_EMAIL LOG_UNBAN_EMAIL].freeze
    REFS = { "actor" => %w[users user_id], "member" => %w[users user_id], "forum" => %w[forums forum_id],
      "topic" => %w[topics topic_id], "post" => %w[posts post_id] }.freeze

    # PHP's serialized positional array grammar. String lengths count bytes.
    # No objects, references, associative keys, nesting or trailing data.
    class LiteralArguments
      def self.parse(value)
        return [] if value == ""
        return unless value.is_a?(String) && value.bytesize <= MAX_BYTES
        scanner = StringScanner.new(value.b)
        return unless scanner.scan(/a:(\d{1,2}):\{/)
        count = scanner[1].to_i
        return if count > 32
        arguments = []
        count.times do |index|
          return unless scanner.scan(/i:(\d{1,2});/) && scanner[1].to_i == index
          if scanner.scan(/s:(\d{1,7}):"/)
            length = scanner[1].to_i
            return if scanner.pos + length > scanner.string.bytesize
            argument = scanner.string.byteslice(scanner.pos, length).force_encoding(Encoding::UTF_8)
            scanner.pos += length
            return unless scanner.scan(/";/) && argument.valid_encoding? && !argument.include?("\0")
          elsif scanner.scan(/i:(-?\d{1,19});/)
            argument = scanner[1].to_i
            return unless argument.between?(-(2**63), 2**63 - 1)
          elsif scanner.scan(/b:([01]);/)
            argument = scanner[1] == "1"
          elsif scanner.scan(/N;/)
            argument = nil
          else
            return
          end
          arguments << argument
        end
        arguments if scanner.scan(/\}/) && scanner.eos?
      end
    end

    def initialize(db, engine)
      raise Invalid, "Unsupported phpBB history profile" unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
      @db, @engine, @columns = db, engine, {}
    end

    def read(issue:)
      return enum_for(__method__, issue: issue) unless block_given?
      @matched_warning_logs = Set.new
      @reference_cache = {}
      warnings(issue) { |row| yield row }
      logs(issue) { |row| yield row }
      reports(issue) { |row| yield row }
      message_cases(issue) { |row| yield row } if BoardMove.preserve_message_reports?
      held_posts(issue) { |row| yield row }
    end

    private

    def columns(table)
      @columns[table] ||= if @db.table_names.include?(table)
        @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='{prefix}#{table}'").rows.flatten
      else
        []
      end
    end

    def available?(table, required, issue)
      return false unless @db.table_names.include?(table)
      return true if (required - columns(table)).empty?
      issue.call("history", nil, "incomplete phpBB #{table} history schema; rows omitted")
      false
    end

    def scan(table, key, required, fields, issue, condition: "1=1")
      return unless available?(table, required, issue)
      selected = fields & columns(table)
      last = 0
      loop do
        rows = select(table, selected, "#{condition} AND `#{key}`>#{last} ORDER BY `#{key}` LIMIT 50", key, issue)
        rows.each { |data| yield data }
        break if rows.size < 50
        next_id = rows.last[key]
        unless positive_id?(next_id) && next_id > last
          issue.call("history", nil, "invalid phpBB history cursor; remaining rows omitted")
          break
        end
        last = next_id
      end
    end

    def select(table, fields, where, key, issue)
      bounded = fields & TEXT_FIELDS
      projection = fields.map do |field|
        name = "`#{field}`"
        bounded.include?(field) ? "CASE WHEN OCTET_LENGTH(#{name})<=#{MAX_BYTES} THEN #{name} ELSE NULL END" : name
      end
      projection += bounded.map { |field| "OCTET_LENGTH(`#{field}`)>#{MAX_BYTES}" }
      @db.query("SELECT #{projection.join(',')} FROM {prefix}#{table} WHERE #{where}").rows.map do |values|
        data = fields.zip(values.first(fields.length)).to_h
        id = data[key]
        bounded.zip(values.drop(fields.length)).each do |field, oversized|
          if oversized == 1 || oversized == true
            issue.call("history", id, "oversized phpBB historical field omitted")
            data.delete(field)
          end
        end
        data.delete_if do |_field, value|
          invalid = !scalar?(value)
          issue.call("history", id, "invalid phpBB historical field omitted") if invalid
          invalid
        end
        data
      end
    end

    def scalar?(value)
      case value
      when String then value.valid_encoding? && !value.include?("\0") && value.bytesize <= MAX_BYTES
      when Integer then value.between?(-(2**63), 2**64 - 1)
      when false, true, nil then true
      else false
      end
    end

    def positive_id?(value) = value.is_a?(Integer) && value.between?(1, MAX_ID)

    def lookup(table, key, id, fields, issue, condition: "1=1")
      return unless positive_id?(id) && columns(table).include?(key)
      rows = select(table, fields & columns(table), "`#{key}`=#{id} AND #{condition} LIMIT 2", key, issue)
      rows.first if rows.one?
    end

    def arguments(data, issue)
      packed = data.delete("log_data")
      parameters = LiteralArguments.parse(packed)
      fields = OPERATIONS.fetch(data.fetch("log_operation"))
      unless parameters && parameters.size <= fields.size
        issue.call("history", data["log_id"], "unsupported phpBB log arguments omitted")
        return {}
      end
      fields.zip(parameters).first(parameters.size).to_h.reject do |field, _value|
        issue.call("history", data["log_id"], "sensitive phpBB log target omitted") if field.nil?
        field.nil?
      end
    end

    def warnings(issue)
      scan("warnings", "warning_id", %w[warning_id], WARNING_FIELDS, issue) do |data|
        id = data["warning_id"]
        actor = nil
        if positive_id?(data["log_id"])
          body = nil
          if (%w[log_id log_type log_operation reportee_id] - columns("log")).empty? && positive_id?(data["user_id"])
            condition = "log_type=3 AND BINARY log_operation='LOG_USER_WARNING_BODY' AND reportee_id=#{data['user_id']}"
            body = lookup("log", "log_id", data["log_id"], LOG_FIELDS, issue, condition: condition)
          end
          if body
            @matched_warning_logs << body["log_id"]
            actor = body["user_id"]
            data["log_user_id"] = actor unless actor.nil?
            data["log_time"] = body["log_time"] if body.key?("log_time")
            data.merge!(arguments(body, issue))
          else
            issue.call("history", id, "matching phpBB warning log unavailable; original IDs retained")
          end
        end
        context = post_context(data, issue)
        row = record("warning", "warnings", id, data["warning_time"], data, issue, actor: actor, member: data["user_id"],
          post: data["post_id"], forum: context["forum_id"], topic: context["topic_id"])
        emit(row, issue) { |entry| yield entry }
      end
    end

    def logs(issue)
      permitted_user = USER_OPERATIONS.map { |operation| "'#{operation}'" }.join(",")
      condition = "(log_type=1 AND LEFT(BINARY log_operation,7)<>'LOG_PM_') OR (log_type=3 AND BINARY log_operation IN (#{permitted_user}))"
      scan("log", "log_id", %w[log_id log_type log_operation], LOG_FIELDS, issue, condition: "(#{condition})") do |data|
        operation = data["log_operation"]
        next if @matched_warning_logs.include?(data["log_id"])
        unless OPERATIONS.key?(operation) && (data["log_type"] == 3 || !%w[LOG_USER_GENERAL LOG_USER_WARNING_BODY].include?(operation))
          issue.call("history", data["log_id"], "unsupported phpBB moderation operation omitted")
          next
        end
        data.merge!(arguments(data, issue))
        kind = case operation
        when "LOG_USER_GENERAL" then "report_note"
        when "LOG_USER_WARNING_BODY" then "warning"
        else "moderation"
        end
        row = record(kind, "log", data["log_id"], data["log_time"], data, issue, actor: data["user_id"], member: data["reportee_id"],
          forum: data["forum_id"], topic: data["topic_id"], post: data["post_id"])
        emit(row, issue) { |entry| yield entry }
      end
    end

    def reports(issue)
      # Both columns are required to distinguish post reports from PMs.
      scan("reports", "report_id", %w[report_id post_id pm_id], REPORT_FIELDS, issue, condition: "post_id>0 AND pm_id=0") do |data|
        id = data["report_id"]
        if positive_id?(data["reason_id"])
          reason = lookup("reports_reasons", "reason_id", data["reason_id"], %w[reason_id reason_title reason_description], issue)
          if reason
            data.merge!(reason.reject { |key, _value| key == "reason_id" })
          else
            issue.call("history", id, "phpBB report reason definition unavailable; original ID retained")
          end
        end
        data["reported_post_format"] = "native_phpbb" if data.key?("reported_post_text") && !data["reported_post_text"].nil?
        context = post_context(data, issue)
        row = record("report", "reports", id, data["report_time"], data, issue, actor: data["user_id"], member: context["poster_id"],
          post: data["post_id"], topic: context["topic_id"], forum: context["forum_id"])
        emit(row, issue) { |entry| yield entry }
      end
    end

    # A reported PM can outlive every mailbox copy. Only a snapshot
    # actually saved by phpBB counts as evidence of its original wording.
    def message_cases(issue)
      required = %w[report_id post_id pm_id report_time report_closed]
      supported = (required - columns("reports")).empty?
      scan("reports", "report_id", required, REPORT_FIELDS, issue, condition: "post_id=0 AND pm_id>0") do |data|
        id = data["report_id"]
        reason = lookup("reports_reasons", "reason_id", data["reason_id"], %w[reason_title reason_description], issue)
        data.merge!(reason) if reason
        message = lookup("privmsgs", "msg_id", data["pm_id"], %w[msg_id author_id message_time message_reported], issue)
        if message
          data.merge!(message.except("msg_id"))
        else
          issue.call("message_case", id, "Original letter unavailable. Kept the private report separately.")
        end
        emit(record(MessageCases::REPORT, "reports", id, data["report_time"], data, issue), issue) { |entry| yield entry }
      end

      # Independently retain orphan flags without inventing reports.
      condition = "message_reported=1"
      if supported
        condition += " AND NOT EXISTS (SELECT 1 FROM {prefix}reports r WHERE r.post_id=0 AND r.pm_id={prefix}privmsgs.msg_id)"
      end
      scan("privmsgs", "msg_id", %w[msg_id message_reported], %w[msg_id author_id message_time message_reported],
        issue, condition: condition) do |data|
        issue.call("message_case", data["msg_id"], "Reported letter has no matching report. Verify on the original board.")
        emit(record(MessageCases::FLAG, "privmsgs", data["msg_id"], data["message_time"], data, issue), issue) { |entry| yield entry }
      end
    end

    def post_context(data, issue)
      context = lookup("posts", "post_id", data["post_id"], CONTEXT_FIELDS, issue) || {}
      %w[forum_id topic_id poster_id].each do |field|
        data["current_#{field}"] = context[field] if context.key?(field)
      end
      context
    end

    def topic_removal_context(data, issue)
      # Stock phpBB stores the reason for a whole-topic removal on the
      # topic, leaving the reasons on its newly removed posts empty.
      # Match the deletion event, not just the current topic ID.
      return unless positive_id?(data["post_delete_time"]) && positive_id?(data["post_delete_user"])
      required = %w[topic_id forum_id topic_visibility topic_delete_time topic_delete_user]
      return unless (required - columns("topics")).empty?
      topic = lookup("topics", "topic_id", data["topic_id"], required + ["topic_delete_reason"], issue)
      return unless topic && topic["forum_id"] == data["forum_id"] && topic["topic_visibility"] == 2 &&
        topic["topic_delete_time"] == data["post_delete_time"] && topic["topic_delete_user"] == data["post_delete_user"]
      data.merge!(topic.slice("topic_visibility", "topic_delete_time", "topic_delete_user", "topic_delete_reason"))
    end

    def held_posts(issue)
      legacy = @engine == "phpbb30"
      state = legacy ? "post_approved" : "post_visibility"
      topic_state = legacy ? "topic_approved" : "topic_visibility"
      hidden_states = legacy ? "0" : "0,2,3"
      condition = "`#{state}` IN (#{hidden_states})"
      topic_required = ["topic_id", "forum_id", "topic_moved_id", topic_state]
      inherited = (topic_required - columns("topics")).empty? &&
        (%w[forum_id topic_id] - columns("posts")).empty? && columns("forums").include?("forum_id")
      if inherited
        # Approved replies can be held by the containing topic's exact state.
        # Require a matching non-moved topic and a known forum; native global
        # announcements are the only known exception to a real forum ID.
        global = columns("topics").include?("topic_type") ? "OR (t.forum_id=0 AND t.topic_type=3)" : ""
        context = "EXISTS (SELECT 1 FROM {prefix}forums f WHERE f.forum_id=t.forum_id) #{global}"
        condition = "(#{condition} OR (`#{state}`=1 AND EXISTS (SELECT 1 FROM {prefix}topics t " \
          "WHERE t.topic_id={prefix}posts.topic_id AND t.forum_id={prefix}posts.forum_id AND t.topic_moved_id=0 " \
          "AND t.`#{topic_state}` IN (#{hidden_states}) AND (#{context}))))"
      elsif @db.table_names.include?("posts")
        issue.call("history", nil, "phpBB inherited topic visibility context incomplete; only explicit post states considered")
      end
      scan("posts", "post_id", ["post_id", state], POST_FIELDS, issue, condition: condition) do |data|
        kind, stamp, actor = if data[state] == 1
          topic = lookup("topics", "topic_id", data["topic_id"],
            topic_required + %w[topic_delete_time topic_delete_user topic_delete_reason], issue)
          unless topic && topic["forum_id"] == data["forum_id"] && topic["topic_moved_id"] == 0 &&
            (legacy ? [0] : [0, 2, 3]).include?(topic[topic_state])
            issue.call("history", data["post_id"], "ambiguous phpBB inherited topic state omitted")
            next
          end
          data.merge!(topic.slice(topic_state, "topic_delete_time", "topic_delete_user", "topic_delete_reason"))
          data["inherited_topic_state"] = true
          if topic[topic_state] == 2
            ["removed", topic["topic_delete_time"], topic["topic_delete_user"]]
          else
            ["pending", nil, nil]
          end
        else
          case data[state]
          when 2 then ["removed", data["post_delete_time"], data["post_delete_user"]]
          when 3 then ["pending", data["post_edit_time"], data["post_edit_user"]]
          else ["pending", data["post_time"], data["poster_id"]]
          end
        end
        topic_removal_context(data, issue) if kind == "removed" && !data["inherited_topic_state"]
        data["post_text_format"] = "native_phpbb" if data.key?("post_text") && !data["post_text"].nil?
        issue.call("history", data["post_id"], "Check phpBB held-post attachments separately in the historical file inventory") if data["post_attachment"] == 1
        row = record(kind, "posts", data["post_id"], stamp, data, issue, actor: actor, member: data["poster_id"],
          forum: data["forum_id"], topic: data["topic_id"], post: data["post_id"])
        emit(row, issue) { |entry| yield entry }
      end
    end

    def record(kind, table, id, time, data, issue, **references)
      return unless positive_id?(id)
      stamp = time.is_a?(Integer) && time.between?(0, MAX_TIME) ? time : 0
      row = { "kind" => kind, "table" => table, "id" => id, "time" => stamp, "data" => data }
      references.each do |key, value|
        name = key.to_s
        next unless positive_id?(value)
        ref_table, field = REFS.fetch(name)
        next if ref_table == "users" && value == 1 # native anonymous pseudo-account
        row[name] = value if reference_exists?(ref_table, field, value, issue)
      end
      row
    end

    def reference_exists?(table, field, id, issue)
      key = [table, id]
      return @reference_cache[key] if @reference_cache.key?(key)
      @reference_cache.shift if @reference_cache.size >= 8192
      @reference_cache[key] = !!lookup(table, field, id, [field], issue)
    end

    def emit(row, issue)
      unless row
        issue.call("history", nil, "invalid phpBB history identifier omitted")
        return
      end
      if JSON.generate(row).bytesize > MAX_BYTES
        # Preserve remaining evidence rather than clipping native text.
        fields = row["data"].keys.select { |field| row["data"][field].is_a?(String) && field != "log_operation" }
        fields.sort_by { |field| -row["data"][field].bytesize }.each do |field|
          row["data"].delete(field)
          issue.call("history", row["id"], "oversized phpBB historical field omitted")
          break if JSON.generate(row).bytesize <= MAX_BYTES
        end
      end
      if JSON.generate(row).bytesize > MAX_BYTES
        issue.call("history", row["id"], "oversized phpBB historical record omitted")
      else
        yield row
      end
    end
  end
end
