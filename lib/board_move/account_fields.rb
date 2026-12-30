require "json"
require_relative "account_standing"

module BoardMove
  # The private archive keeps the original units and names. A reader's
  # later choices travel separately so that unknown bits stay intact.
  module AccountFields
    PHPBB = %w[user_warnings user_last_warning user_new user_topic_show_days user_topic_sortby_type
      user_topic_sortby_dir user_post_show_days user_post_sortby_type user_post_sortby_dir user_options
      user_style user_colour user_birthday user_jabber user_last_search user_last_privmsg user_reminded user_reminded_time].freeze
    SMF = %w[warning pm_prefs mod_prefs id_theme smiley_set total_time_logged_in new_pm alerts id_msg_last_visit].freeze
    MYBB = %w[warningpoints moderateposts moderationtime suspendposting suspensiontime coppauser
      suspendsignature suspendsigtime threadmode showimages showvideos showsigs showavatars showquickreply
      showredirect ppp tpp daysprune showcodebuttons classicpostbit sourceeditor style birthday birthdayprivacy
      buddyrequestsauto away awaydate returndate awayreason referrer referrals reputation timeonline lastpost].freeze
    TEXT = %w[user_topic_sortby_type user_topic_sortby_dir user_post_sortby_type user_post_sortby_dir
      user_colour user_birthday user_jabber mod_prefs smiley_set threadmode birthday birthdayprivacy returndate awayreason].freeze
    PHPBB_BITS = { "show_images" => 1, "show_signatures" => 8, "show_avatars" => 16 }.freeze
    MYBB_MEDIA = { "show_images" => "showimages", "show_videos" => "showvideos",
      "show_signatures" => "showsigs", "show_avatars" => "showavatars" }.freeze
    DEFAULTS = MYBB_MEDIA.keys.to_h { |name| [name, true] }.freeze
    MAX_BYTES = 32_768
    MAX_TEXT = 4096

    module_function

    def columns(engine)
      case engine
      when *AccountStanding::PHPBB then PHPBB
      when *AccountStanding::SMF then SMF
      when "mybb18" then MYBB
      when "rubyboard" then []
      else raise Invalid, "Unknown account profile"
      end
    end

    def scalar?(key, value)
      return true if value.nil?
      if TEXT.include?(key)
        value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
          value.bytesize <= MAX_TEXT && !value.include?("\0")
      else
        value.is_a?(Integer) && value.between?(-(2**31), 2**32 - 1)
      end
    end

    def validate!(record)
      raise Invalid, "Invalid private account fields" unless record.is_a?(Hash) &&
        (record.keys - %w[engine values context reading]).empty?
      engine, values, context = record.values_at("engine", "values", "context")
      choices = record.fetch("reading", {})
      unless values.is_a?(Hash) && (values.keys - columns(engine)).empty? &&
          values.all? { |key, value| scalar?(key, value) } &&
          (engine == "rubyboard" ? context == {} : AccountStanding.valid_context?(engine, context)) &&
          choices.is_a?(Hash) && (choices.keys - DEFAULTS.keys).empty? &&
          choices.values.all? { |value| value == true || value == false } &&
          (!values.empty? || !choices.empty?) && JSON.generate(record).bytesize <= MAX_BYTES
        raise Invalid, "Invalid private account fields"
      end
      record
    end

    def parse(text)
      raise Invalid, "Invalid private account fields" unless text.is_a?(String) && text.bytesize <= MAX_BYTES
      validate!(JSON.parse(text, max_nesting: 3))
    rescue JSON::ParserError
      raise Invalid, "Invalid private account fields"
    end

    def hold(record)
      return if !record || record["engine"] == "rubyboard"
      keys = case record["engine"]
      when *AccountStanding::PHPBB then AccountStanding::PHPBB_VALUES
      when *AccountStanding::SMF then AccountStanding::SMF_VALUES
      when "mybb18" then AccountStanding::MYBB_VALUES
      end
      AccountStanding.hold(record["engine"], record["values"].slice(*keys.keys), record["context"])
    end

    def reading(record)
      return {} unless record
      values = record.fetch("values")
      result = {}
      if (bits = values["user_options"]) && bits >= 0
        PHPBB_BITS.each { |key, mask| result[key] = (bits & mask).positive? }
      elsif record["engine"] == "mybb18"
        MYBB_MEDIA.each do |key, field|
          result[key] = values[field] == 1 if [0, 1].include?(values[field])
        end
      end
      result.merge(record.fetch("reading", {}))
    end

    def with_choices(record, current)
      record ||= { "engine" => "rubyboard", "values" => {}, "context" => {} }
      original = record.except("reading")
      baseline = DEFAULTS.merge(reading(original))
      choices = current.reject { |key, value| baseline.fetch(key) == value }
      return if original["values"].empty? && choices.empty?
      choices.empty? ? original : original.merge("reading" => choices)
    end

    def comparison(record)
      [record["engine"], record["values"].sort, record["context"].sort, record.fetch("reading", {}).sort]
    end
  end
end
