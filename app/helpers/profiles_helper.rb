module ProfilesHelper
  # Preserve an imported fixed offset or uncommon IANA zone while editing
  # other profile fields. Keep the usual short Rails city list.
  def member_zone_options(current)
    zones = ActiveSupport::TimeZone.all.map { |zone| [zone.to_s, zone.name] }
    if MemberClock.valid?(current) && !MemberClock::NAMES.include?(current)
      zones.unshift([current, current])
    end
    zones
  end
end
