# A file release confirmation binds the original forum policy and actual
# signed-in audience. Share the work across files shown on a queue page.
class AttachmentReviewPolicy
  MEMBER_FIELDS = %i[id closed_at suspended_at suspended_until password_digest email_less_status verified_at email].freeze

  def initialize
    @forums = {}
    @versions = {}
    @audiences = {}
  end

  def version(forum)
    @versions[forum.id] ||= begin
      trail = lineage(forum)
      rules = ForumGrant.where(forum_id: trail.map(&:id)).order(:id)
        .pluck(:forum_id, :audience, :group_id, :can_view, :can_read)
      requirements = reader_requirements(trail, rules.group_by(&:first))
      audience = @audiences[requirements] ||= reader_digest(requirements)
      branches = trail.map { |branch| [branch.id, branch.parent_id, branch.category_id, branch.name, branch.access_mode] }
      Digest::SHA256.hexdigest(JSON.generate([branches, rules, audience]))
    end
  end

  private

  def lineage(forum)
    trail = []
    seen = Set.new
    loop do
      raise ForumWrite::Forbidden unless seen.add?(forum.id)
      @forums[forum.id] = forum
      trail << forum
      break unless forum.parent_id

      forum = @forums[forum.parent_id] ||= Forum.find(forum.parent_id)
    end
    trail.reverse
  end

  # ForumAccess intersects read rights with every ancestor. An ordinary
  # member needs one read-grant group for each branch without a read baseline.
  # Equivalent intersections share one audience scan.
  def reader_requirements(trail, grants)
    requirements = trail.filter_map do |forum|
      next if forum.access_mode == "inherit"
      next [] unless %w[public members groups].include?(forum.access_mode)

      rows = grants.fetch(forum.id, [])
      baseline = rows.find { |_, audience, _, _, _| audience == "members" }
      next if forum.access_mode != "groups" && (!baseline || baseline[3] && baseline[4])

      rows.filter_map { |_, audience, group_id, view, read| group_id if audience == "group" && view && read }.sort
    end
    requirements.any?(&:empty?) ? [[]] : requirements.uniq.sort
  end

  def reader_digest(requirements)
    members = Member.where(role: "member")
    requirements.each do |groups|
      members = members.where(id: Membership.where(group_id: groups).select(:member_id))
    end
    candidates = Member.where(role: "owner").or(members).unsuspended.where(closed_at: nil)
      .where.not(password_digest: [nil, ""])
    digest = Digest::SHA256.new
    candidates.select(*MEMBER_FIELDS).find_each do |member|
      digest.update("#{member.id}\n") if member.login_allowed?
    end
    digest.hexdigest
  end
end
