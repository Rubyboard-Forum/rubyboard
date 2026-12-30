module Admin::ArchiveIdentitiesHelper
  STANDING_ENGINES = {
    "phpbb30" => "phpBB 3.0", "phpbb31" => "phpBB 3.1", "phpbb32" => "phpBB 3.2", "phpbb33" => "phpBB 3.3",
    "smf20" => "SMF 2.0", "smf21" => "SMF 2.1", "mybb18" => "MyBB 1.8"
  }.freeze
  STANDING_FIELDS = {
    "phpbb30" => %w[user_warnings user_new],
    "phpbb31" => %w[user_warnings user_new],
    "phpbb32" => %w[user_warnings user_new],
    "phpbb33" => %w[user_warnings user_new],
    "smf20" => %w[warning],
    "smf21" => %w[warning],
    "mybb18" => %w[warningpoints moderateposts moderationtime suspendposting suspensiontime coppauser]
  }.freeze
  SMF_POLICY = %w[warning_enable warning_watch warning_moderate warning_mute warning_decrement postmod_active].freeze
  PHPBB_POLICY = %w[new_member_post_limit warnings_expire_days].freeze
  POLICY_FIELDS = {
    "phpbb30" => PHPBB_POLICY, "phpbb31" => PHPBB_POLICY, "phpbb32" => PHPBB_POLICY, "phpbb33" => PHPBB_POLICY,
    "smf20" => SMF_POLICY, "smf21" => SMF_POLICY, "mybb18" => %w[enablewarningsystem maxwarningpoints coppa]
  }.freeze
  STANDING_FLAGS = %w[user_new moderateposts suspendposting coppauser warning_enable postmod_active enablewarningsystem].freeze
  DISABLED_THRESHOLDS = %w[warning_watch warning_moderate warning_mute new_member_post_limit].freeze
  STANDING_DATES = %w[moderationtime suspensiontime].freeze
  STANDING_REASONS = %w[newcomer warning_review warning_block unknown_policy posting_review consent_review].freeze

  def archived_standing_values(fields)
    engine = fields.fetch("engine", nil)
    values = fields.fetch("values", {})
    return [] unless values.is_a?(Hash)
    STANDING_FIELDS.fetch(engine, []).filter_map do |name|
      next unless values.key?(name)
      value = values[name]
      next unless value.nil? || value.is_a?(Integer)
      [t("archive_standing.fields.#{name}"), archived_standing_value(name, value)]
    end
  end

  def archived_standing_policy(fields)
    context = fields.fetch("context", {})
    return [] unless context.is_a?(Hash)
    POLICY_FIELDS.fetch(fields["engine"], []).filter_map do |name|
      next unless context.key?(name)
      value = context[name]
      if name == "coppa"
        next unless %w[disabled enabled deny].include?(value)
        value = t("archive_standing.coppa.#{value}")
      elsif value.nil? || value.is_a?(Integer)
        value = archived_standing_value(name, value)
      else
        next
      end
      [t("archive_standing.fields.#{name}"), value]
    end
  end

  def archived_standing_value(name, value)
    return t("archive_standing.unknown") if value.nil?
    return t("archive_standing.no_expiry") if name == "warnings_expire_days" && value.zero?
    return t("archive_standing.disabled") if DISABLED_THRESHOLDS.include?(name) && value.zero?
    if STANDING_FLAGS.include?(name)
      return t("archive_standing.flag_#{value}") if [0, 1].include?(value)
    elsif STANDING_DATES.include?(name)
      return t("archive_standing.no_date") if value.zero?
      return l(Time.at(value).in_time_zone, format: :board) if value.between?(1, 2**32 - 1)
    end
    number_with_delimiter(value)
  end

  def archived_standing_reason(record)
    reason = record.standing_hold.to_s
    return unless reason.present?
    t("archive_standing.reasons.#{STANDING_REASONS.include?(reason) ? reason : 'unknown_policy'}")
  end
end
