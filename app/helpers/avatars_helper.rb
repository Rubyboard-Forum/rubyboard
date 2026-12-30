module AvatarsHelper
  def member_avatar(member)
    return if current_member && !current_member.show_avatars?

    version = member.avatar_version
    return pixel(member.avatar) unless version&.match?(/\A[0-9a-f]{24}\z/) && member.login_allowed?

    image_tag member_avatar_path(member, version: version), class: "pixel member-photo",
      alt: "", loading: "lazy", decoding: "async", size: "128x128"
  end
end
