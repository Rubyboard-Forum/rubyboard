module BoardMove
  class MemberDisplay
    def self.import!(row, authors:, issues:)
      fields = DisplayRecord.validate!(row)
      id = row.fetch("member")
      local = authors.fetch(id) { raise Invalid, "Unknown display settings account" }
      identity = ArchiveIdentity.find_by(member_id: local)
      unless identity && identity.status != "guest" && !identity.display_settings?
        raise Invalid, "Missing, duplicate or guest display settings"
      end

      clock = MemberClock.from_transfer(fields)
      if !clock && fields.slice(*DisplayRecord::CLOCK).any?
        issues << { "kind" => "display", "id" => id, "reason" => "Original clock saved privately. Choose a time zone in the profile" }
      elsif fields["dst"] == 2 && fields["zone"].blank?
        issues << { "kind" => "display", "id" => id, "reason" => "Kept current offset. Choose a city for automatic daylight transitions" }
      end
      if fields["language"].present? && !fields.key?("locale")
        issues << { "kind" => "display", "id" => id, "reason" => "Original language saved privately. No matching local translation" }
      end
      alerts = fields.fetch("alerts", {}).slice(*AlertSettings::SWITCHES)
      choices = alerts.transform_keys { |key| ReadingPreferences::ALERT_FIELDS.fetch(key) }
      identity.member.update!(**choices, time_zone: clock || "UTC", theme: fields.fetch("theme", "classic"),
        avatar: fields.fetch("avatar", "fox"), locale: fields.fetch("locale", "en"), show_online: false)
      identity.update!(display_settings: JSON.generate(fields))
    end

    # Keep the native format and language if the reader has left them
    # untouched. A later choice in the profile takes precedence on export.
    def self.export(package, member, identity)
      saved = identity&.display_settings
      fields = if saved
        DisplayRecord.validate_fields!(JSON.parse(saved))
      else
        { "engine" => "rubyboard" }
      end
      if !saved || member.time_zone != (MemberClock.from_transfer(fields) || "UTC")
        fields.except!(*DisplayRecord::CLOCK)
        fields.merge!(MemberClock.transfer(member.time_zone))
      end
      if !saved || fields.fetch("locale", "en") != member.locale
        fields.except!(*DisplayRecord::LANGUAGE, *DisplayRecord::FORMAT)
        fields["locale"] = member.locale
      end
      fields["theme"] = member.theme if !saved || fields.key?("theme") || member.theme != "classic"
      fields["avatar"] = member.avatar if !saved || fields.key?("avatar") || member.avatar != "fox"
      alerts = AlertSettings.local(member, fields["alerts"], imported: !!saved)
      fields["alerts"] = alerts if alerts
      package.add("display", member: member.id, settings: DisplayRecord.validate_fields!(fields))
    end
  end
end
