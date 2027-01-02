module ProfilesHelper
  def post_profile_detail(author)
    return if author.closed?

    @post_profile_details ||= ProfileValue.beside_posts(@posts ? @posts.map(&:member_id).uniq : [author.id], current_member)
    answer = @post_profile_details[author.id]
    return unless answer

    tag.span(class: "profile-detail") do
      safe_join([tag.b(answer.label), tag.bdi(answer.body)], " · ")
    end
  end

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
