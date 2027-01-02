module BoardMove
  # Each choice refers to an immutable saved copy. Query only its index
  # columns. The move guide never needs to decrypt the original content.
  class GuideRestoration
    Copy = Data.define(:source, :engine, :catalog, :rows)

    attr_reader :key, :title, :description, :copies, :documentation

    def self.for(engine)
      options = []
      if %w[phpbb31 phpbb32 phpbb33].include?(engine)
        options << new("notices", "Contact page notice", "NOTICE_CATALOG", "contact-notices",
          "Start with an empty stock notice and turn off the destination form. Check the original formatting before enabling it.",
          ImportedNoticeRecord.notices.where(engine: engine))
      elsif %w[smf20 smf21 mybb18].include?(engine)
        smf = engine.start_with?("smf")
        family = smf ? %w[smf20 smf21] : [engine]
        options << new("activity", "Older forum statistics", "ACTIVITY_CATALOG", "activity-history",
          "Add missing older figures only. Existing figures and recent activity stay as they are.",
          ImportedActivityRecord.where(engine: family))
        if smf
          options << new("holidays", "Calendar holidays", "HOLIDAY_CATALOG", "calendar-archive",
            "Turn off the destination calendar first. Only holidays can be added. Events and permissions stay private.",
            ImportedCalendarRecord.where(engine: family, kind: "holiday"))
        else
          options << new("help", "Help sections and pages", "HELP_CATALOG", "mybb-help",
            "Stage eligible help with its original numbers. Check each disabled section and page before making it available.",
            ImportedHelpRecord.where(engine: engine))
        end
      end
      options.reject { |option| option.copies.empty? }
    end

    def initialize(key, title, variable, documentation, description, records)
      @key, @title, @variable, @documentation, @description = key, title, variable, documentation, description
      @title, @description = I18n.t!("move_checklist.restore.#{key}") if I18n.locale.to_s == "es-ES"
      groups = records.group(:source, :engine, :catalog).order(:source, :engine, :catalog).count
      @copies = groups.map { |identity, rows| Copy.new(*identity, rows) }.uniq(&:catalog).freeze
    end

    def select_catalog(value)
      return if value.nil? || value == ""
      unless value.is_a?(String) && /\A[a-f0-9]{32}\z/.match?(value) && copies.any? { |copy| copy.catalog == value }
        raise Invalid, "Choose an available saved copy."
      end
      value
    end

    def command(catalog)
      selected = select_catalog(catalog)
      raise Invalid, "Missing saved copy." unless selected
      "export RESTORE_#{key.upcase}=yes #{@variable}=#{selected}"
    end
  end
end
