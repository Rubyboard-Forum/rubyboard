require "ipaddr"
require "securerandom"

module BoardMove
  # Inert MyBB control-panel history. A source actor, thread or group ID is
  # historical evidence only. No native scheduler or delivery row is written.
  class StaffHistory
    Definition = Data.define(:kind, :key, :fields, :opaque) do
      def columns = fields.keys
    end
    UINT = 0..4_294_967_295
    USHORT = 0..65_535
    SHORT = -32_768..32_767
    TINY = -128..127
    TEXT = :native_text
    TOKEN = :native_token
    TABLES = {
      "adminlog" => Definition.new("admin_action", nil,
        { "uid" => UINT, "dateline" => UINT, "module" => TOKEN, "action" => TOKEN, "data" => TEXT }.freeze, %w[data].freeze),
      "promotionlogs" => Definition.new("promotion_event", "plid",
        { "plid" => UINT, "pid" => UINT, "uid" => UINT, "oldusergroup" => 200,
          "newusergroup" => SHORT, "dateline" => UINT, "type" => TOKEN }.freeze, [].freeze),
      "delayedmoderation" => Definition.new("scheduled_moderation", "did",
        { "did" => UINT, "type" => TOKEN, "delaydateline" => UINT, "uid" => UINT,
          "fid" => USHORT, "tids" => TEXT, "dateline" => UINT, "inputs" => TEXT }.freeze, %w[tids inputs].freeze),
      "massemails" => Definition.new("mass_mail_content", "mid",
        { "mid" => UINT, "uid" => UINT, "subject" => 200, "message" => TEXT,
          "htmlmessage" => TEXT, "type" => TINY, "format" => TINY, "dateline" => UINT }.freeze, [].freeze)
    }.freeze
    KINDS = TABLES.values.map(&:kind).freeze
    # Reviewed stock modules whose log arguments are IDs, labels and counts.
    # Unknown extension arguments and security/transport modules are omitted.
    ADMIN_ARGUMENT_MODULES = %w[forum-management forum-announcements forum-attachments forum-moderation_queue
      user-users user-groups user-group_promotions user-titles user-banning user-awaiting_activation user-admin_permissions user-mass_mail
      config-thread_prefixes config-badwords config-languages config-calendars config-help_documents config-post_icons
      config-profile_fields config-report_reasons config-smilies config-warning tools-tasks style-themes style-templates].freeze
    OMISSION_REASONS = {
      "unreviewed_admin_module" => "arguments from an unreviewed administration module",
      "network_or_email_identifier" => "a possible network or email identifier",
      "sensitive_marker" => "a possible credential or session marker",
      "invalid_text" => "unsupported input encoding or size"
    }.freeze
    PAGE = 32

    def self.validate!(row)
      definition = TABLES[row["table"]]
      data = row["data"]
      unless row["engine"] == "mybb18" && definition && definition.kind == row["kind"] && data.is_a?(Hash) &&
          row["original"] == {} && row.slice(*HistoryRecord::LINKS).empty? && !row.key?("expires") &&
          HistoryRecord.id?(row["id"]) && row["time"] == data["dateline"] &&
          (!definition.key || data[definition.key] == row["id"])
        raise Invalid, "Invalid staff history record"
      end
      omissions = definition.opaque.map { |field| "#{field}_omission" }
      unless (data.keys - definition.columns - omissions).empty? && (definition.columns - data.keys).empty?
        raise Invalid, "Unexpected staff history fields"
      end
      definition.fields.each do |field, rule|
        value = data[field]
        if definition.opaque.include?(field)
          reason = data["#{field}_omission"]
          valid = if value.nil?
            OMISSION_REASONS.key?(reason) && (reason != "unreviewed_admin_module" || field == "data")
          else
            !data.key?("#{field}_omission") && omission_reason(field, value, data).nil?
          end
        else
          valid = valid_value?(value, rule)
          valid &&= value.length <= 30 if row["table"] == "delayedmoderation" && field == "type"
          valid &&= value.length <= 9 if row["table"] == "promotionlogs" && field == "type"
          if row["table"] == "promotionlogs" && field == "oldusergroup"
            valid &&= value.empty? || /\A\s*-?\d+(?:\s*,\s*-?\d+)*\s*\z/.match?(value)
          end
        end
        raise Invalid, "Invalid or sensitive staff history field" unless valid
      end
      row
    end

    def self.valid_value?(value, rule)
      if rule.is_a?(Range)
        value.is_a?(Integer) && rule.cover?(value)
      elsif value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) && !value.include?("\0")
        case rule
        when TEXT then value.bytesize <= 65_535
        when TOKEN then value.ascii_only? && /\A[a-zA-Z0-9_-]{0,50}\z/.match?(value)
        else value.length <= rule && value.bytesize <= 4 * rule
        end
      else
        false
      end
    end

    def self.omission_reason(field, value, data)
      return "invalid_text" unless valid_value?(value, TEXT)
      return if value.empty?
      if field == "data" && !ADMIN_ARGUMENT_MODULES.include?(data["module"])
        return "unreviewed_admin_module"
      end
      return "network_or_email_identifier" if network_or_email?(value)
      if value.match?(/\b(?:password|passwd|secret|authsecret|token|credential|api[_-]?key|recovery[_-]?code|authorization|cookie|my_post_key|session[_-]?id|ipaddress|ip_address|lastip|registerip)\b/i)
        return "sensitive_marker"
      end
      nil
    end

    def self.network_or_email?(value)
      # Treat possible network addresses and emails conservatively without
      # parsing PHP's serialized arguments or trying to modify their lengths.
      return true if value.match?(/(?:\d{1,3}\.){3}(?:\d{1,3}|[*%])/)
      return true if value.include?("@") && value.match?(/[^\s"<>@]{1,254}@[^\s"<>@]{1,253}\.[^\s"<>@]{1,63}/)
      value.scan(/[0-9a-f]{0,4}(?::[0-9a-f]{0,4}){2,8}/i).any? do |candidate|
        next false if candidate.bytesize > 45
        begin
          IPAddr.new(candidate).ipv6?
        rescue IPAddr::InvalidAddressError, IPAddr::AddressFamilyError
          false
        end
      end
    end
    private_class_method :valid_value?, :network_or_email?

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
    end

    def export(package)
      return [] unless BoardMove.preserve_staff_history? && @engine == "mybb18"
      package.history_key
      origin = SecureRandom.hex(16)
      TABLES.filter_map do |table, definition|
        next unless @db.table_names.include?(table)
        total = 0
        each_row(table, definition) do |fields|
          total += 1
          id = definition.key ? fields.fetch(definition.key) : total
          masked = sanitize_fields(fields, definition, id)
          record = HistoryRecord.build({ "kind" => definition.kind, "table" => table, "id" => id,
            "time" => masked.fetch("dateline"), "data" => masked }, engine: @engine, origin: origin)
          raise Invalid, "Staff history record omitted" unless package.add_history(record, preserved: true)
        end
        table if total.positive?
      end
    end

    private

    def sanitize_fields(fields, definition, id)
      definition.opaque.each do |field|
        reason = self.class.omission_reason(field, fields[field], fields)
        if reason
          fields[field] = nil
          fields["#{field}_omission"] = reason
          @issue.call("staff_history", id, "Staff archive omitted #{field} due to #{OMISSION_REASONS.fetch(reason)}")
        end
      end
      fields
    end

    def each_row(table, definition)
      available = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.to_h { |name, type, *| [name, type] }
      expected = @db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.first.first
      return if expected.zero?
      unless (definition.columns - available.keys).empty?
        raise Invalid, "Incomplete #{table} staff history schema"
      end
      unless definition.fields.all? { |name, rule| bounded_column?(available.fetch(name), rule) }
        raise Invalid, "Unsupported #{table} staff history column types or widths"
      end
      names = definition.columns.map { |name| "`#{name}`" }.join(",")
      if definition.key
        each_keyed(table, definition, names, expected) { |row| yield row }
      else
        # adminlog has no primary key. Order by every retained value, with
        # a full-byte digest so MySQL's text sort prefix cannot reorder
        # different long arguments. Identical projected rows are retained
        # individually and get distinct ordinals in this archive origin.
        each_log(table, definition, names, expected) { |row| yield row }
      end
    end

    def bounded_column?(type, rule)
      return false unless type.is_a?(String)
      if rule.is_a?(Range)
        /\A(?:tinyint|smallint|mediumint|int|bigint)(?:\(\d+\))?(?: unsigned)?\z/.match?(type)
      elsif rule == TEXT
        %w[text tinytext].include?(type)
      else
        match = /\A(?:varchar|char)\((\d+)\)\z/.match(type)
        match && match[1].to_i.between?(1, rule == TOKEN ? 50 : rule)
      end
    end

    def each_keyed(table, definition, names, expected)
      seen = 0
      last = nil
      key = definition.key
      loop do
        where = last ? "WHERE `#{key}`>#{last}" : ""
        rows = @db.query("SELECT #{names} FROM {prefix}#{table} #{where} ORDER BY `#{key}` LIMIT #{PAGE}").rows
        rows.each do |values|
          fields = definition.columns.zip(values).to_h
          id = fields.fetch(key)
          unless id.is_a?(Integer) && id.positive? && UINT.cover?(id) && (!last || id > last)
            raise Invalid, "Invalid staff history source key"
          end
          seen += 1
          raise Invalid, "Unexpected staff history row count" if seen > expected
          yield fields
          last = id
        end
        break if rows.size < PAGE
      end
      raise Invalid, "Incomplete staff history for #{table}" unless seen == expected
    end

    def each_log(table, definition, names, expected)
      offset = 0
      order = "dateline,uid,BINARY `module`,BINARY `action`,SHA2(CAST(`data` AS BINARY),256),BINARY `data`"
      loop do
        rows = @db.query("SELECT #{names} FROM {prefix}#{table} ORDER BY #{order} LIMIT #{PAGE} OFFSET #{offset}").rows
        rows.each do |values|
          offset += 1
          raise Invalid, "Unexpected staff history row count" if offset > expected
          yield definition.columns.zip(values).to_h
        end
        break if rows.size < PAGE
      end
      raise Invalid, "Incomplete staff history for #{table}" unless offset == expected
    end
  end
end
