# A request-local availability check for the report form and member receipts.
# Never use the result to grant access to a case.
class Report::Reviewers
  # At most the reporter, author and original resolver are disqualified.
  SAMPLE_SIZE = 4

  def initialize
    @moderators = {}
  end

  def available_for?(report)
    available?(report.forum, reporter_id: report.reporter_id, author_id: report.author_id,
      resolver_id: report.resolution&.resolver_id)
  end

  def available?(forum, reporter_id:, author_id:, resolver_id: nil)
    conflicts = [reporter_id, author_id, resolver_id]
    return true if (owners - conflicts).any?

    ids = @moderators[forum.id] ||= moderators_for(forum)
    (ids - conflicts).any?
  end

  private

  def candidates
    Member.unsuspended.where.not(password_digest: nil)
  end

  # Owners can moderate every reachable forum.
  def owners
    @owners ||= candidates.where(role: "owner").find_each.lazy
      .filter_map { |member| member.id if member.login_allowed? }.take(SAMPLE_SIZE).to_a
  end

  def moderators_for(forum)
    source = forum.access_mode == "inherit" ? forum.trail.reverse.find { |node| node.access_mode != "inherit" } : forum
    return [] unless source

    groups = source.forum_grants.where(audience: "group", can_moderate: true).select(:group_id)
    members = Membership.where(group_id: groups).select(:member_id)
    # A grant alone doesn't account for ancestor restrictions or local bans.
    candidates.where(id: members).select(:id).find_each.lazy
      .filter_map { |member| member.id if ForumAccess.for(member).moderator?(forum) }.take(SAMPLE_SIZE).to_a
  end
end
