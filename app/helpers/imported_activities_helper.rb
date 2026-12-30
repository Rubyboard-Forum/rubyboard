module ImportedActivitiesHelper
  def activity_observation(entry)
    if entry.kind == "daily"
      date = entry.fields.fetch("date")
      return date if date.first(4) != "0000" && Date.valid_date?(*date.split("-").map(&:to_i), Date::GREGORIAN)
      t("imported_activity.invalid_date", date: date)
    else
      seconds = entry.fields.fetch("dateline")
      return t("imported_activity.missing_time") if seconds.zero?
      Time.at(seconds).utc.strftime("%F %T UTC")
    end
  end
end
