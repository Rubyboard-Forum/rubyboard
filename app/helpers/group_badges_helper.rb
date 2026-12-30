module GroupBadgesHelper
  # Only the optional public label and colour are published. Membership and
  # the internal group name stay private to the control panel.
  def member_badges(member)
    groups = member.groups.select { |group| group.badge.present? }.sort_by(&:id)
    return if groups.empty?

    tag.span(class: "member-badges") do
      safe_join(groups.map do |group|
        mark = tag.svg(viewBox: "0 0 12 12", width: 12, height: 12, aria: { hidden: true }) do
          tag.path(d: "M1 1h10v7H9v2H7v1H5v-1H3V8H1Z", fill: group.color, stroke: "#283851")
        end
        tag.span(safe_join([mark, group.badge]), class: "member-badge")
      end)
    end
  end
end
