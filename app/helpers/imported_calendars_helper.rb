module ImportedCalendarsHelper
  ANNUAL_YEARS = { "smf20" => "0004", "smf21" => "1004" }.freeze

  def holiday_schedule(date, engine)
    # Keep the source year verbatim. Each SMF series uses its own leap
    # year as an annual marker, and historical dates may be invalid.
    parts = /\A(\d{4})-(\d{2})-(\d{2})\z/.match(date)
    if parts
      year, month, day = parts.captures.map(&:to_i)
      if year.positive? && Date.valid_date?(year, month, day, Date::GREGORIAN)
        return t("imported_calendar.fixed") unless parts[1] == ANNUAL_YEARS[engine]
        return t("imported_calendar.annual", month: t("date.month_names").fetch(month), day: day)
      end
    end
    t("imported_calendar.invalid_date")
  end
end
