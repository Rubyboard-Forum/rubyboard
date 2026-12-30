require "set"

module BoardMove
  # phpBB's UCP stores global subscriptions under option IDs, which can
  # differ from the classes delivering the alerts. In particular four
  # approve/disapprove classes share the unprefixed moderation_queue ID.
  class PhpbbAlertSettings
    ENGINES = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    USER_SETTINGS = %w[user_notify user_notify_pm user_notify_type user_allow_massemail].freeze
    OPTIONS = %w[post topic quote bookmark pm moderation_queue needs_approval report
                 group_request admin_activate_user].freeze
    OPTIONS_33 = (OPTIONS + %w[forum report_pm report_pm_closed report_post_closed update_maintenance]).freeze
    BY_VERSION = { "phpbb30" => [].freeze, "phpbb31" => OPTIONS, "phpbb32" => OPTIONS, "phpbb33" => OPTIONS_33 }.freeze
    PORTABLE = { "reply" => "post", "new_topic" => "topic" }.freeze
    NUMBERS = %w[tinyint smallint mediumint int bigint].freeze
    FRESH = %w[user_id user_type group_id user_inactive_reason user_lastvisit user_lastpost_time user_email].freeze
    RULES = BY_VERSION.transform_values do |options|
      names = options.product(%w[board email jabber]).map { |pair| pair.join("_") }
      Set.new(USER_SETTINGS + names).freeze
    end.freeze

    def self.valid_rules?(engine, rules)
      return false unless RULES.key?(engine) && rules.is_a?(Hash)
      rules.all? do |name, value|
        RULES.fetch(engine).include?(name) && value.is_a?(Integer) &&
          value.between?(0, name == "user_notify_type" ? 2 : 1)
      end
    end

    def initialize(db, engine, tag: nil)
      raise BoardTransfer::Invalid, "Expected a phpBB profile" unless ENGINES.include?(engine)
      if tag && !(tag.is_a?(String) && tag.ascii_only? && /\A[a-f0-9]{12}\z/.match?(tag))
        raise BoardTransfer::Invalid, "Invalid destination import tag"
      end
      @db, @engine, @tag = db, engine, tag
      @written = Set.new
      @types = BY_VERSION.fetch(engine).to_h { |name| [name == "moderation_queue" ? name : "notification.type.#{name}", name] }
      @methods = { (engine == "phpbb31" ? "" : "notification.method.board") => "board",
        "notification.method.email" => "email", "notification.method.jabber" => "jabber" }
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      members.each_slice(250) do |ids|
        ids.each { |id| validate_id!(id) }
        unless users.key?("user_id") && users.key?("user_type")
          ids.each { |id| issue.call("alerts", id, "phpBB alert settings unavailable") }
          next
        end
        fields = USER_SETTINGS & users.keys
        selected = (["user_id"] + fields).join(",")
        rows = @db.query(<<~SQL).rows
          SELECT #{selected} FROM {prefix}users
          WHERE user_id IN (#{ids.join(",")}) AND user_type IN (0,1,3) ORDER BY user_id
        SQL
        settings = {}
        rows.each do |id, *values|
          rules = fields.zip(values).to_h
          rules.select! { |key, value| self.class.valid_rules?(@engine, { key => value }) }
          if rules.size != USER_SETTINGS.size
            issue.call("alerts", id, "Missing or invalid phpBB delivery settings omitted")
          end
          settings[id] = rules
        end
        read_options(settings, issue) unless legacy? || settings.empty?
        settings.each do |id, rules|
          next if rules.empty?
          result = { "engine" => @engine, "rules" => rules }
          PORTABLE.each do |key, option|
            value = rules["#{option}_board"]
            result[key] = value == 1 unless value.nil?
          end
          yield id, result
        end
      end
    end

    # NativeAccounts inserts disabled members directly, bypassing phpBB's
    # registration hook that also subscribes users to post and topic email.
    # No transport rows, automatic watches or private-message mail are enabled.
    def write(member:, fields:, issue:)
      validate_id!(member)
      warn = ->(reason) { issue.call("alerts", member, reason); false }
      return warn.call("Invalid phpBB alert preferences omitted") unless valid_fields?(fields)
      unless @tag && !@written.include?(member) && ((FRESH + USER_SETTINGS) - users.keys).empty?
        return warn.call("Fresh disabled phpBB member could not be verified")
      end
      unless legacy? || available?
        return warn.call("Destination phpBB notifications table unavailable")
      end
      @transactional ||= @db.require_transactional!(legacy? ? %w[users] : %w[users user_notifications])
      return warn.call("Fresh disabled phpBB member could not be verified") unless fresh?(member)
      if !legacy? && @db.query("SELECT 1 FROM {prefix}user_notifications WHERE user_id=#{member} LIMIT 1 FOR UPDATE").rows.any?
        return warn.call("Existing phpBB notifications left unchanged")
      end

      rules = fields.fetch("rules")
      board = {}
      rules.each do |key, value|
        board[key.delete_suffix("_board")] = value if key.end_with?("_board")
      end
      PORTABLE.each { |key, option| board[option] = fields[key] ? 1 : 0 if fields.key?(key) }
      if rules.any? { |key, value| !key.end_with?("_board") && (value != 0 || !USER_SETTINGS.include?(key)) }
        warn.call("Outbound and automatic subscription preferences omitted from phpBB")
      end
      if fields.key?("mention") || (board.keys - @types.values).any?
        warn.call("No matching phpBB board alert for some preferences")
      end
      @types.each do |type, option|
        next unless board.key?(option)
        @db.insert("user_notifications", user_id: member, item_id: 0, item_type: type,
          method: @methods.key("board"), notify: board.fetch(option))
      end
      @written << member
      true
    end

    private

    def legacy? = @engine == "phpbb30"

    def validate_id!(id)
      return if id.is_a?(Integer) && id.between?(2, 2**32 - 1)
      raise BoardTransfer::Invalid, "Invalid phpBB alert account"
    end

    def valid_fields?(fields)
      return false unless fields.is_a?(Hash) && (fields.keys - %w[engine rules reply new_topic mention]).empty?
      return false unless %w[reply new_topic mention].all? { |key| !fields.key?(key) || [true, false].include?(fields[key]) }
      engine, rules = fields.values_at("engine", "rules")
      if engine == @engine
        self.class.valid_rules?(engine, rules)
      else
        (ENGINES + %w[rubyboard mybb18 smf20 smf21]).include?(engine) && rules == {}
      end
    end

    def columns(table)
      @db.query(<<~SQL).rows.filter_map do |name, type, length|
        SELECT column_name,data_type,character_maximum_length FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
        if NUMBERS.include?(type)
          [name, :integer]
        elsif %w[char varchar].include?(type)
          [name, length]
        end
      end.to_h
    end

    def users
      @users ||= columns("users").select { |name, type| name == "user_email" ? type.is_a?(Integer) : type == :integer }
    end

    def available?
      @notifications ||= columns("user_notifications")
      return false unless %w[user_id item_id notify].all? { |name| @notifications[name] == :integer }
      { "item_type" => @types, "method" => @methods }.all? do |name, options|
        width = @notifications[name]
        width.is_a?(Integer) && width >= options.keys.map(&:size).max
      end
    end

    # Keep query results bounded to the stock options per member even on
    # installations with extensions, per-item rows or duplicate 3.1 records.
    def read_options(settings, issue)
      unless available?
        settings.each_key { |id| issue.call("alerts", id, "Source phpBB notifications table unavailable") }
        return
      end
      invalid = Set.new
      rows = @db.query(<<~SQL).rows
        SELECT user_id,
          CASE WHEN item_id=0 AND BINARY item_type IN ('#{@types.keys.join("','")}') THEN item_type END AS known_type,
          CASE WHEN BINARY method IN ('#{@methods.keys.join("','")}') THEN method END AS known_method,
          COUNT(*), MIN(notify)
        FROM {prefix}user_notifications WHERE user_id IN (#{settings.keys.join(",")})
        GROUP BY user_id, known_type, known_method ORDER BY user_id, known_type, known_method
      SQL
      rows.each do |id, type, method, count, value|
        if count == 1 && @types.key?(type) && @methods.key?(method) && [0, 1].include?(value)
          settings.fetch(id)["#{@types.fetch(type)}_#{@methods.fetch(method)}"] = value
        else
          invalid << id
        end
      end
      invalid.each { |id| issue.call("alerts", id, "Unsupported, invalid or duplicate phpBB notification choices omitted") }
    end

    def fresh?(member)
      result = @db.query(<<~SQL)
        SELECT user_email FROM {prefix}users WHERE user_id=#{member}
          AND user_type=1 AND user_inactive_reason=3 AND group_id=0
          AND user_lastvisit=0 AND user_lastpost_time=0
          AND user_notify=0 AND user_notify_pm=0 AND user_notify_type=0 AND user_allow_massemail=0
          FOR UPDATE
      SQL
      email = result.rows.dig(0, 0)
      result.in_transaction? && result.rows.one? && email.is_a?(String) && email.ascii_only? &&
        /\Arb-#{@tag}-[1-9][0-9]{0,18}@example\.invalid\z/.match?(email)
    end
  end
end
