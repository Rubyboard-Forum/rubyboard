require_relative "community_history"
require_relative "native_member_fingerprints"

module BoardMove
  # Delivered inbox entries are evidence, not work for a delivery queue.
  # Native item IDs can refer to posts, users, messages or extension objects.
  # Keep them inert even when their numbers match current board objects.
  class AlertHistory < CommunityHistory
    KIND = "alert_history"
    KINDS = [KIND].freeze
    OWNER = "alert_owner"
    PHPBB = record(KIND, "notification_id",
      %w[notification_type_id item_id item_parent_id user_id notification_read notification_time],
      member: "user_id", time: "notification_time")
    SMF = record(KIND, "id_alert",
      %w[alert_time id_member id_member_started member_name content_type content_id content_action is_read extra],
      member: "id_member", time: "alert_time")
    SMF_TEXT = %w[member_name content_type content_action extra].freeze

    def self.definitions(engine)
      case engine
      when "phpbb31", "phpbb32", "phpbb33" then { "notifications" => PHPBB }
      when "smf21" then { "user_alerts" => SMF }
      else {}
      end
    end

    def self.validate!(row)
      definition = definitions(row["engine"])[row["table"]]
      fields = row.fetch("data")
      unless row["kind"] == KIND && definition && !row.key?("expires") &&
          row["id"] == fields[definition.keys.first] && row["time"] == fields[definition.time] &&
          row["original"].keys == ["member"] && row["original"] == definition.references(fields) &&
          (definition.columns - fields.keys).empty? && valid_fields?(definition, fields)
        raise Invalid, "Invalid earlier notification"
      end
      row
    end

    def self.valid_fields?(definition, fields)
      if definition == PHPBB
        return false unless (fields.keys - PHPBB.columns - ["notification_type_name"]).empty? &&
          PHPBB.columns.all? { |key| HistoryRecord.timestamp?(fields[key]) } &&
          fields["notification_type_id"] <= 65_535 && [0, 1].include?(fields["notification_read"])
        !fields.key?("notification_type_name") || text?(fields["notification_type_name"])
      else
        (fields.keys - SMF.columns).empty? &&
          (SMF.columns - SMF_TEXT).all? { |key| HistoryRecord.timestamp?(fields[key]) } &&
          SMF_TEXT.all? { |key| text?(fields[key], extra: key == "extra") }
      end
    end

    def self.text?(value, extra: false)
      value.is_a?(String) && value.valid_encoding? && !value.include?("\0") &&
        (extra ? value.bytesize <= 65_535 : value.length <= 255)
    end

    def export(package, links:)
      return [] unless BoardMove.preserve_alerts?
      definitions = self.class.definitions(@engine)
      return [] if definitions.empty?
      package.history_key
      table, definition = definitions.first
      return [] unless @db.table_names.include?(table)
      origin = SecureRandom.hex(16)
      previous = omitted = unnamed = total = 0
      # Keep the text of one page at a time. Never query notification_data.
      enum_for(:each_row, table, definition).each_slice(64) do |page|
        names = type_names(page) if definition == PHPBB
        page.each do |data|
          id = data.fetch(definition.keys.first)
          raise Invalid, "Invalid or repeated notification ID" unless HistoryRecord.id?(id) && id > previous
          previous = id
          member = data.fetch(definition.links.fetch(:member))
          unless HistoryRecord.id?(member) && links.fetch("member").include?(member)
            omitted += 1
            next
          end
          if names
            name = names[data.fetch("notification_type_id")]
            data["notification_type_name"] = name if name
            unnamed += 1 unless name
          end
          row = { "kind" => KIND, "table" => table, "time" => data.fetch(definition.time),
            "id" => id, "member" => member, "data" => data }
          package.add_history(HistoryRecord.build(row, engine: @engine, origin: origin), preserved: true)
          total += 1
        end
      end
      if omitted.positive?
        package.add("issue", kind: KIND, id: 0, reason: "#{omitted} earlier notifications omitted for unavailable recipients")
      end
      if unnamed.positive?
        package.add("issue", kind: KIND, id: 0, reason: "#{unnamed} earlier notifications retained without a verified type name")
      end
      total.positive? ? [table] : []
    end

    private

    def type_names(page)
      if @type_table.nil?
        @type_table = @db.table_names.include?("notification_types") &&
          (%w[notification_type_id notification_type_name] - @db.query("SHOW COLUMNS FROM {prefix}notification_types").rows.map(&:first)).empty?
      end
      return {} unless @type_table
      ids = page.map { |row| row.fetch("notification_type_id") }.uniq
      raise Invalid, "Invalid notification types" unless ids.all? { |id| id.is_a?(Integer) && id.between?(0, 65_535) }
      rows = @db.query(<<~SQL).rows
        SELECT notification_type_id, MIN(notification_type_name)
        FROM {prefix}notification_types WHERE notification_type_id IN (#{ids.join(",")})
        GROUP BY notification_type_id HAVING COUNT(*)=1
      SQL
      rows.select { |_, name| self.class.text?(name) && !name.empty? }.to_h
    end

    # A native clone can reuse a numeric ID. Record the identity of the
    # mapped recipient once per origin before any of their archived rows.
    # This proof stays in native history and is never part of a package.
    class Owners
      def self.validate!(row)
        unless row["kind"] == OWNER && row["table"] == OWNER && ENGINES.include?(row["engine"]) &&
            row["time"] == 0 && !row.key?("expires") && row["member"] == row["id"] &&
            row["original"] == { "member" => row["id"] } && row["data"].keys == ["fingerprint"] &&
            row["data"]["fingerprint"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(row["data"]["fingerprint"])
          raise Invalid, "Invalid earlier notification owner"
        end
      end

      def initialize(db, engine)
        @engine = engine
        @native = NativeMemberFingerprints.new(db, engine)
        @owners = {}
      end

      def save(store, row, accounts)
        member = row["member"]
        return unless member
        key = [row["origin"], member]
        return if @owners.key?(key)
        @signatures ||= @native.fetch(accounts.ids.values)
        fingerprint = @signatures[member]
        raise Invalid, "Missing earlier notification recipient" unless fingerprint
        proof = { "kind" => OWNER, "table" => OWNER, "id" => member, "member" => member,
          "time" => 0, "data" => { "fingerprint" => fingerprint } }
        store.append(HistoryRecord.build(proof, engine: @engine, origin: row["origin"]))
        @owners[key] = true
      end

      def register(row, members)
        key = row.values_at("origin", "member")
        raise Invalid, "Duplicate or mismatched notification owner" if row["engine"] != @engine || @owners.key?(key)
        @signatures ||= @native.fetch(members)
        @owners[key] = @signatures[row["member"]] == row.dig("data", "fingerprint")
      end

      def retained(row, issue)
        return row unless row["member"]
        return row if @owners[row.values_at("origin", "member")]
        @detached ||= Set.new
        if @detached.add?(row["member"])
          issue.call(KIND, 0, "Earlier notifications retained without a link to a changed or unavailable recipient")
        end
        row.except("member")
      end
    end
  end
end
