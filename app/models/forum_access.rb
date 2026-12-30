# A snapshot of one reader's permissions across the board. Build a fresh one
# under the write lock when authorising a mutation.
class ForumAccess
  ACTIONS = %i[view read create_topic reply edit moderate].freeze
  MEMBER_DEFAULT = (ACTIONS - [:moderate]).freeze
  GUEST_DEFAULT = %i[view read].freeze
  NONE = [].freeze

  class Request < ActiveSupport::CurrentAttributes
    attribute :policies
  end

  def self.with_request_cache(&block)
    Request.set(policies: {}, &block)
  end

  def self.invalidate!
    Request.policies&.clear
  end

  def self.for(member)
    cache = Request.policies
    return new(member) unless cache

    # A notification fan-out should not retain a board per subscriber.
    key = member&.id
    cache.fetch(key) do
      cache.shift if cache.size >= 12
      cache[key] = new(member)
    end
  end

  def initialize(member, explain: false)
    @rights = {}
    @explanations = {} if explain
    Forum.with_connection do |db|
      isolation = :repeatable_read if db.adapter_name == "PostgreSQL" && !db.transaction_open?
      db.transaction(isolation: isolation) do
        # Don't accept a stale session, an unsaved role or a pending applicant.
        actor = Member.find_by(id: member.id) if member&.persisted?
        @actor = actor if actor&.login_allowed?
        build_permissions
      end
    end
  end

  def allowed?(forum_or_id, action)
    id = forum_or_id.is_a?(Forum) ? forum_or_id.id : forum_or_id
    @rights.fetch(id, NONE).include?(action)
  end

  def signed_in? = !@actor.nil?
  def owner? = @actor&.staff? == true
  def moderator?(forum_or_id) = allowed?(forum_or_id, :moderate)

  # Keep a peer protected even while their account is suspended. Use the
  # preloaded membership list on topic pages and one grant query per forum.
  def can_moderate_member?(member, forum)
    return false unless signed_in? && moderator?(forum) && member&.persisted? && @actor.id != member.id
    return true if owner?
    return false if member.staff?

    @moderator_groups ||= {}
    group_ids = @moderator_groups[forum.id] ||= begin
      source = forum.access_mode == "inherit" ? forum.trail.reverse.find { |item| item.access_mode != "inherit" } : forum
      source ? source.forum_grants.where(audience: "group", can_moderate: true).pluck(:group_id).to_set : Set.new
    end
    member.groups.none? { |group| group_ids.include?(group.id) }
  end

  def posting_banned?(forum)
    @posting_bans&.key?(forum.id)
  end

  def ban_ends_at(forum)
    @posting_bans&.fetch(forum.id, nil)
  end

  def ids_for(action)
    @rights.filter_map { |id, rights| id if rights.include?(action) }
  end

  def explanation(forum)
    @explanations&.fetch(forum.id, nil)
  end

  private

  def build_permissions
    # Visit reachable branches only. Malformed cycles and orphans stay hidden.
    branches = Forum.unscoped.pluck(:id, :parent_id, :access_mode).group_by { |_, parent_id, _| parent_id }
    grants = owner? ? {} : matching_grants.group_by(&:forum_id)
    queue = branches.fetch(nil, []).dup
    queue.each do |id, parent_id, mode|
      parent = @rights[parent_id]
      rules = grants.fetch(id, NONE)
      local = nil
      @rights[id] = if owner?
        ACTIONS
      elsif mode == "inherit"
        parent || defaults
      else
        local = local_rights(mode, rules)
        # Moderation can start at any readable branch. An explicit local
        # policy replaces inherited moderation without affecting its siblings.
        parent ? restrict_to_parent(local, parent) : local
      end
      describe(id, parent_id, mode, rules, local) if @explanations
      queue.concat(branches.fetch(id, NONE))
    end
    # Apply local posting bans after inheritance. They cannot remove rights
    # in a neighbouring forum, including an independently moderated child.
    apply_posting_bans if @actor && !owner?
  end

  def apply_posting_bans
    @posting_bans = ForumBan.active.where(member_id: @actor.id).pluck(:forum_id, :expires_at).to_h
    @posting_bans.each_key do |id|
      removed = @rights.fetch(id, NONE) - GUEST_DEFAULT
      @rights[id] = @rights.fetch(id, NONE) & GUEST_DEFAULT
      @explanations[id][:posting_ban] = removed if @explanations&.key?(id)
    end
  end

  def describe(id, parent_id, mode, grants, local)
    if owner?
      @explanations[id] = { baseline: I18n.t("admin_permissions.explanation.board_owner"), baseline_rights: ACTIONS, groups: {}, source_id: id }
    elsif mode == "inherit" && parent_id
      @explanations[id] = @explanations.fetch(parent_id).merge(inherited_from: parent_id)
    elsif mode == "inherit"
      @explanations[id] = { baseline: I18n.t("admin_permissions.explanation.top_level"), baseline_rights: defaults, groups: {}, source_id: id }
    else
      baseline = grants.find { |grant| grant.audience != "group" }
      excluded = mode == "staff" || (!@actor && mode != "public")
      description, baseline_rights = if excluded
        [I18n.t("admin_permissions.explanation.excluded"), NONE]
      elsif mode == "groups"
        [I18n.t("admin_permissions.explanation.groups_only"), NONE]
      elsif baseline
        [I18n.t("admin_permissions.explanation.#{baseline.audience}_row"), actions_for(baseline)]
      else
        [I18n.t("admin_permissions.explanation.defaults"), defaults]
      end
      group_rights = excluded ? {} : grants.select { |grant| grant.audience == "group" }
        .to_h { |grant| [grant.group_id, actions_for(grant)] }
      @explanations[id] = {
        baseline: description, baseline_rights: baseline_rights, groups: group_rights,
        source_id: id, restricted_by: parent_id, restricted_rights: (local || NONE) - @rights.fetch(id)
      }
    end
  end

  def restrict_to_parent(local, parent)
    parent.include?(:read) ? local & (parent | [:moderate]) : local & parent
  end

  def defaults = @actor ? MEMBER_DEFAULT : GUEST_DEFAULT

  def matching_grants
    return ForumGrant.where(audience: "guests") unless @actor

    group_ids = Membership.where(member_id: @actor.id).select(:group_id)
    ForumGrant.where(audience: "members").or(ForumGrant.where(audience: "group", group_id: group_ids))
  end

  def local_rights(mode, grants)
    return NONE if mode == "staff" || (!@actor && mode != "public")
    return NONE unless %w[public members groups].include?(mode)

    baseline = grants.find { |grant| grant.audience != "group" }
    rights = if mode == "groups"
      NONE
    elsif baseline
      actions_for(baseline)
    else
      defaults
    end
    grants.each { |grant| rights |= actions_for(grant) if grant.audience == "group" }
    rights &= GUEST_DEFAULT unless @actor
    rights.include?(:read) ? rights : rights & [:view]
  end

  def actions_for(grant)
    return NONE unless grant.can_view?
    ACTIONS.select { |action| grant["can_#{action}"] }
  end
end
