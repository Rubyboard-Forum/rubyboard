require "set"

module BoardMove
  # Stock MyBB 1.8 distinguishes automatic thread subscriptions, private
  # message banners, mail delivery, and system PMs about buddy requests.
  # None of these is a general notification preference for forum activity.
  class MybbAlertSettings
    RULES = {
      "allownotices" => [0, 1].freeze,
      "subscriptionmethod" => [0, 1, 2, 3].freeze,
      "pmnotice" => [0, 1, 2].freeze,
      "pmnotify" => [0, 1].freeze,
      "buddyrequestspm" => [0, 1].freeze
    }.freeze
    BOOLEAN_KEYS = %w[reply new_topic mention].freeze
    IDENTITY = %w[uid usergroup email].freeze
    ACTIVITY = %w[lastactive lastvisit].freeze
    INTEGER_TYPES = %w[tinyint smallint mediumint int bigint].freeze
    COLUMNS = (RULES.keys + IDENTITY + ACTIVITY).freeze

    def self.valid_rules?(engine, rules)
      engine == "mybb18" && rules.is_a?(Hash) && rules.all? do |name, value|
        value.is_a?(Integer) && RULES.fetch(name, []).include?(value)
      end
    end

    def initialize(db, engine, tag: nil)
      raise BoardTransfer::Invalid, "Expected MyBB 1.8" unless engine == "mybb18"
      if tag && (!tag.is_a?(String) || !tag.ascii_only? || !/\A[a-f0-9]{12}\z/.match?(tag))
        raise BoardTransfer::Invalid, "Invalid destination import tag"
      end
      @db, @tag = db, tag
      @written = Set.new
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      selected = RULES.keys & columns.keys
      return if selected.empty? || !columns.key?("uid")
      members.each_slice(250) do |batch|
        unless batch.all? { |id| member_id?(id) }
          raise BoardTransfer::Invalid, "Invalid MyBB member selection"
        end
        next if batch.empty?
        @db.query("SELECT uid,#{selected.join(',')} FROM {prefix}users WHERE uid IN (#{batch.join(',')}) ORDER BY uid").rows.each do |member, *values|
          rules = selected.zip(values).to_h
          rules.select! do |name, value|
            valid = value.is_a?(Integer) && RULES.fetch(name).include?(value)
            issue.call("alerts", member, "Unsupported MyBB #{name} preference omitted") unless valid
            valid
          end
          yield member, { "engine" => "mybb18", "rules" => rules } unless rules.empty?
        end
      end
    end

    # The caller supplies only IDs allocated by NativeAccounts for this
    # package, before reconciling membership. Guard the identity and initial
    # settings again under lock so an existing account cannot be repurposed.
    # The caller owns the surrounding transaction.
    def write(member:, fields:, issue:)
      raise BoardTransfer::Invalid, "Invalid destination member" unless member_id?(member)
      warn = lambda do |reason|
        issue.call("alerts", member, reason)
        false
      end
      unless valid_fields?(fields)
        return warn.call("Invalid MyBB alert preferences omitted")
      end
      available = RULES.keys & columns.keys
      return warn.call("MyBB alert settings storage unavailable") if available.empty?
      unless @tag && (IDENTITY - columns.keys).empty? && !@written.include?(member)
        return warn.call("Fresh disabled MyBB member could not be verified")
      end
      @db.require_transactional!(%w[users])
      current = initial_settings(member, available)
      return warn.call("Fresh disabled MyBB member could not be verified") unless current

      updates = {}
      fields.fetch("rules").each do |name, value|
        unless available.include?(name)
          warn.call("MyBB #{name} preference storage unavailable")
          next
        end
        replacement = safe_value(name, value)
        warn.call("MyBB #{name} retained with a safe delivery setting") unless value == replacement
        updates[name] = replacement
      end
      BOOLEAN_KEYS.each do |key|
        warn.call("MyBB has no matching #{key} alert preference") if fields.key?(key)
      end
      # These switches are silenced even if missing from the source record.
      %w[allownotices pmnotify].each { |name| updates[name] = 0 if available.include?(name) }
      if available.include?("subscriptionmethod") && !updates.key?("subscriptionmethod") && current["subscriptionmethod"] == 2
        updates["subscriptionmethod"] = 1
      end
      # A PM transport can cause a mail notification on arrival. Require
      # verifiable storage for the mail opt-out before enabling that transport.
      unless available.include?("pmnotify")
        if updates["subscriptionmethod"] == 3
          updates["subscriptionmethod"] = 1
          warn.call("MyBB private-message subscription delivery omitted")
        end
        if updates["buddyrequestspm"] == 1
          updates.delete("buddyrequestspm")
          warn.call("MyBB buddy request delivery omitted")
        end
      end
      updates.reject! { |name, value| current[name] == value }
      @db.update("users", "uid", member, updates) unless updates.empty?
      @written << member
      true
    end

    private

    def valid_fields?(fields)
      return false unless fields.is_a?(Hash) && (fields.keys - (["engine", "rules"] + BOOLEAN_KEYS)).empty? &&
        BOOLEAN_KEYS.all? { |key| !fields.key?(key) || [true, false].include?(fields[key]) }
      engine = fields["engine"]
      rules = fields["rules"]
      if engine == "mybb18"
        self.class.valid_rules?(engine, rules)
      else
        (ENGINES + ["rubyboard"]).include?(engine) && rules.is_a?(Hash) && rules.empty?
      end
    end

    def safe_value(name, value)
      case name
      when "allownotices", "pmnotify" then 0
      when "subscriptionmethod" then value == 2 ? 1 : value
      when "pmnotice" then value == 2 ? 1 : value
      else value
      end
    end

    def initial_settings(member, available)
      selected = (IDENTITY + (ACTIVITY & columns.keys) + available).uniq
      values = @db.query("SELECT #{selected.join(',')} FROM {prefix}users WHERE uid=#{member} FOR UPDATE").rows
      return unless values.one?
      current = selected.zip(values.first).to_h
      unless current["uid"].eql?(member) && current["usergroup"].eql?(7) && current["email"].is_a?(String) &&
          current["email"].ascii_only? && /\Arb-#{@tag}-[1-9][0-9]{0,18}@example\.invalid\z/.match?(current["email"]) &&
          (ACTIVITY & columns.keys).all? { |name| current[name].eql?(0) }
        return
      end
      return unless available.all? do |name|
        baseline = name == "allownotices" ? 0 : columns.fetch(name)
        # The new account explicitly disables mass mail. Other stock alert
        # values must still be at the declared database defaults.
        baseline != :unknown && current[name].eql?(baseline)
      end
      current
    end

    def member_id?(id) = id.is_a?(Integer) && id.between?(1, 2**32 - 1)

    def columns
      @columns ||= @db.query(<<~SQL).rows.filter_map do |name, type, default|
        SELECT column_name,data_type,column_default FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}users'
      SQL
        next unless COLUMNS.include?(name)
        if name == "email"
          [name, nil] if %w[char varchar].include?(type)
        elsif INTEGER_TYPES.include?(type)
          parsed = if default.nil? || default == "NULL"
            nil
          elsif /\A-?[0-9]+\z/.match?(default.to_s)
            Integer(default)
          elsif /\A'-?[0-9]+'\z/.match?(default.to_s)
            Integer(default[1...-1])
          else
            :unknown
          end
          [name, parsed]
        end
      end.to_h
    end
  end
end
