# Older boards can record a UTC offset with no location. A numeric lookup
# in Rails picks a region, which could change that offset in summer.
class MemberClock
  NAMES = ActiveSupport::TimeZone.all.map(&:name).freeze
  IDENTIFIERS = TZInfo::Timezone.all_identifiers.to_set.freeze
  FIXED = /\AUTC([+-])(\d{2}):([0-5]\d)\z/

  def self.valid?(name)
    NAMES.include?(name) || IDENTIFIERS.include?(name) || !fixed_minutes(name).nil?
  end

  def self.fixed_minutes(name)
    match = FIXED.match(name.to_s)
    return unless match
    minutes = match[2].to_i * 60 + match[3].to_i
    minutes = -minutes if match[1] == "-"
    minutes if minutes.between?(-840, 900)
  end

  def self.fixed_name(minutes)
    hours, remainder = minutes.abs.divmod(60)
    format("UTC%s%02d:%02d", minutes.negative? ? "-" : "+", hours, remainder)
  end

  def self.resolve(name)
    minutes = fixed_minutes(name)
    return name unless minutes

    seconds = minutes * 60
    offset = TZInfo::TimezoneOffset.new(seconds, 0, name)
    info = TZInfo::DataSources::ConstantOffsetDataTimezoneInfo.new(name, offset)
    ActiveSupport::TimeZone.create(name, seconds, TZInfo::DataTimezone.new(info))
  end

  def self.from_transfer(fields)
    zone = fields["zone"]
    if zone.present?
      return "UTC" if zone == "UTC"
      return unless IDENTIFIERS.include?(zone)
      label = fields["zone_label"]
      return zone if label == zone
      return "UTC" if zone == "Etc/UTC"
      return label if NAMES.include?(label) && ActiveSupport::TimeZone[label].tzinfo.identifier == zone
      ActiveSupport::TimeZone.all.find { |item| item.tzinfo.identifier == zone }&.name || zone
    elsif fields.key?("offset")
      dst = fields.fetch("dst", 0)
      dst = fields["dst_active"] if dst == 2
      return unless dst
      fixed_name(fields["offset"] + 60 * dst)
    end
  end

  def self.transfer(name)
    if (minutes = fixed_minutes(name))
      # A legacy +14:00 with summer time enabled can display +15:00.
      summer = minutes > 840 ? 1 : 0
      { "offset" => minutes - 60 * summer, "dst" => summer }
    elsif name == "UTC"
      { "zone" => "UTC" }
    else
      { "zone" => ActiveSupport::TimeZone[name].tzinfo.identifier, "zone_label" => name }
    end
  end
end
