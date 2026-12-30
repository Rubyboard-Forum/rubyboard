module ImportedSiteSettingsHelper
  def imported_site_original_value(field, fields)
    return fields[field] unless field == "time_zone"

    parts = []
    parts << fields["zone_label"] if fields["zone_label"].present? && fields["zone_label"] != fields["zone"]
    parts << fields["zone"] if fields["zone"].present?
    if fields["offset"].is_a?(Integer)
      offset = fields["offset"]
      hours, minutes = offset.abs.divmod(60)
      parts << format("UTC%s%02d:%02d", offset.negative? ? "-" : "+", hours, minutes)
    end
    if [0, 1, 2].include?(fields["dst"])
      parts << t("imported_site_settings.daylight.#{fields['dst']}")
    end
    parts.join(" · ").presence
  end

  def imported_site_value(value, unavailable: false)
    return t("imported_site_settings.not_recorded") if unavailable && value.nil?
    return t("imported_site_settings.empty_value") if value.nil? || value == ""

    value
  end
end
