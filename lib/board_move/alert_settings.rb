module BoardMove
  # The three switches only govern notices on the board. A native delivery
  # rule is useful for a return trip, but never confers consent to send mail.
  module AlertSettings
    SWITCHES = %w[mention reply new_topic].freeze
    KEYS = (SWITCHES + %w[engine rules]).freeze
    MAX_RULES = 192

    def self.adapter(engine)
      case engine
      when "mybb18"
        require_relative "mybb_alert_settings"
        MybbAlertSettings
      when "smf20", "smf21"
        require_relative "smf_alert_settings"
        SmfAlertSettings
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        require_relative "phpbb_alert_settings"
        PhpbbAlertSettings
      end
    end

    def self.valid?(fields)
      return false unless fields.is_a?(Hash) && (fields.keys - KEYS).empty?
      switches = fields.slice(*SWITCHES)
      return false unless switches.values.all? { |value| value == true || value == false }

      engine, rules = fields.values_at("engine", "rules")
      return false unless rules.is_a?(Hash) && rules.size <= MAX_RULES
      return false if rules.empty? && switches.empty?
      return false unless rules.all? { |key, value| key.is_a?(String) && key.bytesize <= 100 && value.is_a?(Integer) }
      return rules.empty? if engine == "rubyboard"

      native = adapter(engine)
      native && (rules.empty? || native.valid_rules?(engine, rules))
    end

    def self.local(member, original, imported:)
      choices = member.alert_choices
      return choices.merge("engine" => "rubyboard", "rules" => {}) unless imported

      # Older packages have no switches. Preserve an omitted default until
      # the member changes it, so a no-op round trip remains exact.
      fields = original ? original.dup : { "engine" => "rubyboard", "rules" => {} }
      choices.each do |name, enabled|
        fields[name] = enabled if fields.key?(name) || !enabled
      end
      fields unless fields.size == 2 && fields["rules"].empty?
    end

    # Compare against what the destination actually stored. For example,
    # a reader may change a mention setting on a board that cannot represent
    # their original digest schedule. Only the changed fields should move.
    def self.restore(original, written, current)
      return original if written == current
      return current unless original && current && written

      merged = original.dup
      SWITCHES.each do |key|
        next if current[key] == written[key]
        current.key?(key) ? merged[key] = current[key] : merged.delete(key)
      end
      if current["rules"] != written["rules"]
        if original["engine"] == current["engine"]
          rules = original.fetch("rules").dup
          (written.fetch("rules").keys | current.fetch("rules").keys).each do |key|
            next if written["rules"][key] == current["rules"][key]
            current["rules"].key?(key) ? rules[key] = current["rules"][key] : rules.delete(key)
          end
          merged["rules"] = rules
        else
          # Never interpret rules from a different native profile.
          merged.merge!(current.slice("engine", "rules"))
        end
      end
      merged unless merged.size == 2 && merged["rules"].empty?
    end
  end
end
