module BoardMove
  # The source records review indicators. We do not recreate native
  # warnings, sanctions, group grants or automatic release schedules.
  module AccountStanding
    UINT = 2**32 - 1
    INT = 2**31 - 1
    PHPBB = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    SMF = %w[smf20 smf21].freeze
    REASONS = %w[newcomer warning_review warning_block unknown_policy posting_review consent_review].freeze
    BIT = (0..1)
    PERCENT = (0..100)
    PHPBB_CONTEXT = { "new_member_post_limit" => (0..255), "warnings_expire_days" => (0..INT) }.freeze
    SMF_CONTEXT = {
      "warning_watch" => PERCENT, "warning_moderate" => PERCENT, "warning_mute" => PERCENT,
      "warning_enable" => BIT, "warning_decrement" => PERCENT, "postmod_active" => BIT
    }.freeze
    MYBB_CONTEXT = {
      "enablewarningsystem" => BIT, "maxwarningpoints" => (1..INT), "coppa" => %w[disabled enabled deny].freeze
    }.freeze
    PHPBB_VALUES = { "user_warnings" => (0..127), "user_new" => BIT }.freeze
    SMF_VALUES = { "warning" => PERCENT }.freeze
    MYBB_VALUES = {
      "warningpoints" => (0..UINT), "moderateposts" => BIT, "moderationtime" => (0..UINT),
      "suspendposting" => BIT, "suspensiontime" => (0..UINT), "coppauser" => BIT
    }.freeze

    module_function

    # Read only exact, unique setting names. Incomplete installer layouts and
    # corrupt/ambiguous settings provide no basis for a guessed default.
    def context(db, engine)
      definitions = context_fields(engine)
      raise ArgumentError, "Unsupported account standing profile" unless definitions
      table, name, value = if PHPBB.include?(engine)
        %w[config config_name config_value]
      elsif SMF.include?(engine)
        %w[settings variable value]
      else
        %w[settings name value]
      end
      return {} unless db.table_names.include?(table)
      columns = db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
      return {} unless ([name, value] - columns).empty?
      names = definitions.keys
      names = names - %w[warning_enable warning_decrement] + ["warning_settings"] if SMF.include?(engine)
      literals = names.map { |key| "'#{key}'" }.join(",")
      result = {}
      db.query(<<~SQL).rows.each do |key, count, raw|
        SELECT BINARY #{name},COUNT(*),MIN(CASE WHEN OCTET_LENGTH(#{value})<=64 THEN #{value} END)
        FROM {prefix}#{table}
        WHERE BINARY #{name} IN (#{literals})
        GROUP BY BINARY #{name}
      SQL
        next unless count == 1 && names.include?(key)
        if key == "warning_settings"
          tuple = raw.split(",", -1) if raw.is_a?(String) && raw.ascii_only?
          if tuple&.size == 3
            enabled, limit, decrement = tuple.zip([BIT, PERCENT, PERCENT]).map { |part, range| parse_setting(part, range) }
            if [enabled, limit, decrement].none?(&:nil?)
              result["warning_enable"], result["warning_decrement"] = enabled, decrement
            end
          end
        elsif (parsed = parse_setting(raw, definitions.fetch(key)))
          result[key.to_s] = parsed
        end
      end
      result
    end

    def valid_context?(engine, hash)
      definitions = context_fields(engine)
      return false unless definitions && hash.is_a?(Hash)
      hash.all? do |key, value|
        key.is_a?(String) && definitions.key?(key) && valid_scalar?(value, definitions.fetch(key))
      end
    end

    def hold(engine, values, context)
      definitions = value_fields(engine)
      return "unknown_policy" unless definitions && values.is_a?(Hash) && valid_context?(engine, context)
      # Legacy reduced layouts supply nil for unavailable fields. Existing
      # native account/group and MyBB completeness checks remain independent.
      return "unknown_policy" unless values.all? do |key, value|
        key.is_a?(String) && definitions.key?(key) && (value.nil? || valid_scalar?(value, definitions.fetch(key)))
      end
      if PHPBB.include?(engine)
        return "newcomer" if values["user_new"] == 1
        return "warning_review" if values["user_warnings"].to_i.positive?
      elsif SMF.include?(engine)
        return smf_hold(values["warning"], context)
      else
        return "consent_review" if values["coppauser"] == 1
        # The posting paths rely on these flags. Native scheduled cleanup,
        # not wall-clock calculation, clears flags plus deadlines. Even an
        # orphaned nonzero deadline calls for review of this offline snapshot.
        return "posting_review" if %w[moderateposts moderationtime suspendposting suspensiontime].any? { |key| values[key].to_i.positive? }
        return "warning_review" if values["warningpoints"].to_i.positive?
      end
      nil
    end

    def smf_hold(score, context)
      return unless score.to_i.positive?
      # Both stock branches test mute before moderation. They do not consult
      # the warning-system or post-moderation configuration toggle here.
      # Never substitute zero or the installer threshold for a missing row.
      mute, moderate = context.values_at("warning_mute", "warning_moderate")
      return "warning_block" if mute&.positive? && score >= mute
      return "posting_review" if moderate&.positive? && score >= moderate
      return "unknown_policy" if mute.nil? || moderate.nil?
      "warning_review"
    end
    private_class_method :smf_hold

    def context_fields(engine)
      return PHPBB_CONTEXT if PHPBB.include?(engine)
      return SMF_CONTEXT if SMF.include?(engine)
      MYBB_CONTEXT if engine == "mybb18"
    end
    private_class_method :context_fields

    def value_fields(engine)
      return PHPBB_VALUES if PHPBB.include?(engine)
      return SMF_VALUES if SMF.include?(engine)
      MYBB_VALUES if engine == "mybb18"
    end
    private_class_method :value_fields

    def valid_scalar?(value, definition)
      if definition.is_a?(Range)
        value.is_a?(Integer) && definition.cover?(value)
      else
        value.is_a?(String) && value.ascii_only? && definition.include?(value)
      end
    end
    private_class_method :valid_scalar?

    def parse_setting(raw, definition)
      if definition.is_a?(Range) && raw.is_a?(String)
        return unless raw.ascii_only? && raw.bytesize <= 10 && /\A(?:0|[1-9][0-9]*)\z/.match?(raw)
        raw = raw.to_i
      end
      raw if valid_scalar?(raw, definition)
    end
    private_class_method :parse_setting
  end
end
