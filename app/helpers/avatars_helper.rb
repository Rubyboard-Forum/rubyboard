module AvatarsHelper
  def member_avatar(member)
    return if current_member && !current_member.show_avatars?

    version = member.avatar_version
    return pixel(member.avatar) unless version&.match?(/\A[0-9a-f]{24}\z/) && member.login_allowed?

    still = member_avatar_path(member, version: version)
    motion = member_avatar_path(member, version: version, motion: 1)
    tag.picture(class: "pixel avatar-picture") do
      tag.source(srcset: motion, type: "image/webp", media: "(prefers-reduced-motion: no-preference)") +
        image_tag(still, class: "member-photo", alt: "", loading: "lazy", decoding: "async", size: "128x128")
    end
  end
end
