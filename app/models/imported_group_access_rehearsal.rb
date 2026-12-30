# Restore only explicitly selected, verifiable RubyBoard group-only policies.
# The private archive remains evidence. PHP ACLs and ambiguous cases stay held.
class ImportedGroupAccessRehearsal
  class Conflict < StandardError; end
  class Incomplete < StandardError; end
  RIGHTS = ForumAccess::ACTIONS.map { |action| "can_#{action}" }.freeze
  LIMIT = 25
  GroupGrant = Data.define(:source_id, :source_name, :group, :rights, :members, :active)
  Entry = Data.define(:source_id, :forum, :status, :grants, :parent, :viewers, :readers, :active_readers) do
    def ready? = status == :ready
  end

  attr_reader :entries, :hold, :coverage

  def initialize(source)
    @source = source
    @entries = []
    @coverage = {}
    @base_statuses = {}
    @receipt = MoveReceipt.find_by(source: source)
    unless @receipt&.engine == "rubyboard"
      @hold = :wrong_source
      return
    end
    load_proof
    @entries = @policies.keys.sort.map { |id| entry(id) }
  rescue Incomplete, BoardMove::Invalid, ActiveRecord::Encryption::Errors::Base, JSON::ParserError
    @hold = :incomplete
    @entries = []
  end

  def selection(ids)
    unless !hold && ids.is_a?(Array) && ids.size.between?(1, LIMIT) && ids.uniq.size == ids.size &&
        ids.all? { |id| id.is_a?(String) && /\A[1-9]\d{0,18}\z/.match?(id) }
      raise Conflict, I18n.t("access_rehearsal.invalid_selection")
    end
    wanted = ids.map(&:to_i).sort
    chosen = entries.select { |item| wanted.include?(item.source_id) }
    raise Conflict, I18n.t("access_rehearsal.changed") unless chosen.map(&:source_id) == wanted && chosen.all?(&:ready?)
    chosen
  end

  def token(owner, selected, page:)
    verifier.generate([@source, owner.id, page, selected.map(&:source_id), signature], purpose: :apply, expires_in: 20.minutes)
  end

  def self.apply!(source:, actor:, approval:, confirmed:)
    raise Conflict, I18n.t("access_rehearsal.confirm_required") unless confirmed == "1"
    verified = Rails.application.message_verifier(:imported_group_access).verified(approval.to_s, purpose: :apply)
    unless verified.is_a?(Array) && verified.size == 5 && verified.first(2) == [source, actor.id] && verified[3].is_a?(Array)
      raise Conflict, I18n.t("access_rehearsal.changed")
    end
    _, _, page, ids, digest = verified
    Forum.uncached do
      Forum.transaction do
        owner = Member.lock.find(actor.id)
        raise ForumWrite::Forbidden unless owner.staff? && owner.login_allowed?
        plan = new(source)
        selected = plan.selection(ids.map(&:to_s))
        raise Conflict, I18n.t("access_rehearsal.changed") unless plan.signature == digest
        guests = GuestAccessChange.new
        selected.each do |item|
          forum = Forum.lock.find(item.forum.id)
          raise Conflict, I18n.t("access_rehearsal.changed") unless forum.access_mode == "staff"
          if forum.forum_grants.empty?
            item.grants.each do |grant|
              forum.forum_grants.create!(audience: "group", group_id: grant.group.id, **grant.rights)
            end
          end
          forum.update!(access_mode: "groups")
        end
        ForumAccess.invalidate!
        guests.compare!
        raise Conflict, I18n.t("access_rehearsal.guest_changed") unless guests.changes.empty?
        [selected.size, page]
      end
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, ActiveRecord::StaleObjectError, ActiveRecord::RecordNotFound
    raise Conflict, I18n.t("access_rehearsal.changed")
  ensure
    ForumAccess.invalidate!
  end

  def signature
    Digest::SHA256.hexdigest(JSON.generate([@receipt.checksum, @receipt.packaged, @receipt.table_counts, @archive_digest,
      @refs_signature, @forums.values.map { |forum| forum.values_at(:id, :parent_id, :category_id, :name, :access_mode) },
      @live_grants.sort, @groups.values.map { |group| group.values_at(:id, :name, :updated_at) }, @memberships.sort,
      @member_state.sort, @group_refs_counts.sort, @member_refs_counts.sort, @local_bans]))
  end

  private

  def verifier = Rails.application.message_verifier(:imported_group_access)
  def require_proof(condition) = (raise Incomplete unless condition)
  def positive?(value) = BoardMove::HistoryRecord.id?(value)

  def load_proof
    expected = { "forums" => "branch", "groups" => "access_group", "members" => "member", "memberships" => "access_member", "categories" => "section" }
    expected.each do |table, kind|
      require_proof(@receipt.table_counts.key?(table) && @receipt.table_counts[table].is_a?(Integer) &&
        @receipt.table_counts[table] == @receipt.packaged.fetch(kind, 0))
    end
    %w[forum_grants forum_bans imported_access_records].each do |table|
      require_proof(@receipt.table_counts[table].is_a?(Integer) && @receipt.table_counts[table] >= 0)
    end
    refs = ImportReference.where(source: @source, kind: %w[forum group author claimed_author category]).order(:id).to_a
    @refs_signature = refs.map { |ref| ref.values_at(:id, :kind, :original_id, :local_id, :original_name) }
    @forum_map = map_refs(refs.select { |ref| ref.kind == "forum" }, "forums")
    @group_map = map_refs(refs.select { |ref| ref.kind == "group" }, "groups")
    @member_map = map_refs(refs.select { |ref| %w[author claimed_author].include?(ref.kind) }, "members")
    @category_map = map_refs(refs.select { |ref| ref.kind == "category" }, "categories")
    @coverage = { forums: @forum_map.size, groups: @group_map.size, members: @member_map.size, memberships: @receipt.table_counts["memberships"] }
    @category_ids = local_ids(@category_map).to_set
    @forums = Forum.order(:id).select(:id, :name, :parent_id, :category_id, :access_mode).index_by(&:id)
    @groups = Group.where(id: local_ids(@group_map)).order(:id).index_by(&:id)
    require_proof(local_ids(@forum_map).all? { |id| @forums.key?(id) } && @groups.size == @group_map.size)
    require_proof(Category.where(id: @category_ids.to_a).count == @category_map.size)
    require_proof(ImportReference.where(kind: "forum", local_id: local_ids(@forum_map)).group(:local_id).count.values.all? { |count| count == 1 })
    require_proof(ImportReference.where(kind: "category", local_id: @category_ids.to_a).group(:local_id).count.values.all? { |count| count == 1 })
    @source_by_local = @forum_map.values.to_h { |ref| [ref.local_id, ref.original_id] }
    @children = @forums.values.group_by(&:parent_id)
    @policies, @source_groups = {}, {}
    @source_grants = Hash.new { |hash, id| hash[id] = [] }
    @source_members = Hash.new { |hash, id| hash[id] = Set.new }
    @member_groups = Hash.new { |hash, id| hash[id] = Set.new }
    @bans = []
    read_archive
    read_destination
  end

  def map_refs(refs, table)
    require_proof(refs.size == @receipt.table_counts[table] && refs.all? { |ref| positive?(ref.original_id) && positive?(ref.local_id) } &&
      refs.map(&:original_id).uniq.size == refs.size && refs.map(&:local_id).uniq.size == refs.size)
    refs.index_by(&:original_id)
  end

  def local_ids(map) = map.values.map(&:local_id)

  def read_archive
    digest = Digest::SHA256.new
    counts = Hash.new(0)
    tables = Hash.new(0)
    position = 0
    ImportedAccessRecord.where(source: @source).find_each(cursor: %i[position id], order: %i[asc asc], batch_size: 250) do |record|
      require_proof(record.fields.is_a?(Hash))
      row = BoardMove::AccessRecord.validate!(record.fields)
      require_proof(record.position == position && record.kind == row["type"])
      position += 1
      counts[record.kind] += 1
      tables[row.fetch("table")] += 1
      group = row["type"] == "access_group" ? row["id"] : row["group"]
      require_proof(record.local_group_id == @group_map[group]&.local_id && record.local_member_id == @member_map[row["member"]]&.local_id &&
        record.local_forum_id == @forum_map[row["forum"]]&.local_id)
      digest.update(JSON.generate([record.position, record.kind, record.local_group_id, record.local_member_id, record.local_forum_id, record.payload]))
      case [row["type"], row["table"]]
      when ["access_group", "groups"] then load_group(row)
      when ["access_member", "memberships"] then load_membership(row)
      when ["access_rule", "forums"] then load_policy(row)
      when ["access_rule", "forum_grants"] then load_grant(row)
      when ["access_ban", "members"], ["access_ban", "forum_bans"], ["access_ban", "previous_import"]
        require_proof(@member_map.key?(row["member"]) && (!row["forum"].to_i.positive? || @forum_map.key?(row["forum"])))
        @bans << [row["member"], row["forum"].to_i] if row["active"] == true
      when ["access_rule", "previous_import"]
        # Earlier native evidence can explain a decision but never grants rights.
      else
        raise Incomplete
      end
    end
    BoardMove::AccessRecord::KINDS.each { |kind| require_proof(counts[kind] == @receipt.packaged.fetch(kind, 0)) }
    %w[forums groups memberships forum_grants forum_bans].each { |table| require_proof(tables[table] == @receipt.table_counts[table]) }
    require_proof(tables["previous_import"] == @receipt.table_counts["imported_access_records"])
    require_proof(@policies.keys.sort == @forum_map.keys.sort && @source_groups.keys.sort == @group_map.keys.sort)
    @archive_digest = digest.hexdigest
  end

  def load_group(row)
    id = row.fetch("id")
    data = row.fetch("data")
    require_proof(@group_map.key?(id) && !@source_groups.key?(id) && data["id"] == id &&
      data["name"] == row["name"] && @group_map[id].original_name == row["name"])
    @source_groups[id] = row["name"]
  end

  def load_membership(row)
    member, group = row.values_at("member", "group")
    require_proof(row["active"] == true && @member_map.key?(member) && @group_map.key?(group) &&
      row["data"] == { "member_id" => member, "group_id" => group } && @source_members[group].add?(member))
    @member_groups[member] << group
  end

  def load_policy(row)
    id, data = row.values_at("forum", "data")
    require_proof(@forum_map.key?(id) && !@policies.key?(id) && data.keys.sort == %w[access_mode parent_id] &&
      Forum::ACCESS_MODES.include?(data["access_mode"]) && (data["parent_id"].nil? || @forum_map.key?(data["parent_id"])))
    @policies[id] = data
  end

  def load_grant(row)
    id, group, data = row.values_at("forum", "group", "data")
    audience = data["audience"]
    require_proof(@forum_map.key?(id) && ForumGrant::AUDIENCES.include?(audience) && data.keys.sort == (["audience"] + RIGHTS).sort &&
      (audience == "group" ? @group_map.key?(group) : group == 0) && RIGHTS.all? { |right| [true, false].include?(data[right]) } &&
      @source_grants[id].none? { |old| old["group"] == group && old.dig("data", "audience") == audience })
    @source_grants[id] << row
  end

  def read_destination
    @memberships = Membership.where(group_id: local_ids(@group_map)).order(:group_id, :member_id).pluck(:group_id, :member_id)
    @current_memberships = @memberships.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
    @group_refs_counts = ImportReference.where(kind: "group", local_id: local_ids(@group_map)).group(:local_id).count
    @member_refs_counts = ImportReference.where(kind: %w[author claimed_author], local_id: local_ids(@member_map)).group(:local_id).count
    @live_grants = ForumGrant.where(forum_id: local_ids(@forum_map)).order(:forum_id, :audience, :group_id).group_by(&:forum_id)
      .transform_values { |rows| rows.map { |grant| [grant.audience, grant.group_id, *grant.values_at(*RIGHTS)] } }
    member_ids = @source_members.values.flat_map(&:to_a).uniq.map { |id| @member_map.fetch(id).local_id }
    identities = ArchiveIdentity.where(member_id: member_ids).index_by(&:member_id)
    @member_state = Member.where(id: member_ids).order(:id).to_h do |member|
      identity = identities[member.id]
      [member.id, [identity&.status, identity&.claimed_at?, member.closed?, member.staff?, member.suspended?,
        member.password_digest.blank?, member.login_allowed?, member.updated_at]]
    end
    @local_bans = ForumBan.active.where(member_id: member_ids).order(:id).pluck(:member_id, :forum_id, :expires_at)
  end

  def entry(id)
    forum = @forums.fetch(@forum_map.fetch(id).local_id)
    parent = @forums[forum.parent_id]
    status = base_status(id, forum)
    if [:ready, :already].include?(status) && !parents_match?(id)
      status = :parent_pending
    end
    grants = @source_grants[id].filter_map do |row|
      next unless row.dig("data", "audience") == "group"
      group = @groups[@group_map.fetch(row["group"]).local_id]
      members = @source_members[row["group"]]
      active = members.count { |member| @member_state.dig(@member_map.fetch(member).local_id, 6) }
      GroupGrant.new(row["group"], @source_groups.fetch(row["group"]), group, row.fetch("data").slice(*RIGHTS), members.size, active)
    end
    viewers = readers = active_readers = 0
    if [:ready, :already].include?(status)
      members = grants.flat_map { |grant| @source_members[grant.source_id].to_a }.uniq
      members.each do |member|
        rights = effective_source_rights(id, member)
        viewers += 1 if rights.include?("can_view")
        if rights.include?("can_read")
          readers += 1
          active_readers += 1 if @member_state.dig(@member_map.fetch(member).local_id, 6)
        end
      end
    end
    Entry.new(id, forum, status, grants, parent, viewers, readers, active_readers)
  end

  def base_status(id, forum)
    @base_statuses[id] ||= source_status(id, forum)
  end

  def source_status(id, forum)
    source_policy = @policies.fetch(id)
    return :changed_tree unless tree_matches?(id, forum)
    return :source_mode unless source_policy["access_mode"] == "groups"
    grants = @source_grants[id]
    return :general_rules if grants.any? { |row| row.dig("data", "audience") != "group" }
    return :moderation if grants.any? { |row| row.dig("data", "can_moderate") }
    return :invalid_grants unless grants.all? { |row| valid_rights?(row.fetch("data")) }
    return :no_grants if grants.empty? || grants.none? { |row| row.dig("data", "can_view") }
    group_ids = grants.map { |row| row.fetch("group") }
    source_members = group_ids.flat_map { |group| @source_members[group].to_a }.to_set
    return :source_restriction if @bans.any? { |member, banned_forum| source_members.include?(member) && [0, id].include?(banned_forum) }
    return :membership_changed unless group_ids.all? { |group| trusted_group?(group) }
    return :unclaimed_members if source_members.any? { |member| !@member_state.dig(@member_map.fetch(member).local_id, 1) }
    proposed = grants.map { |row| ["group", @group_map.fetch(row["group"]).local_id, *row.fetch("data").values_at(*RIGHTS)] }.sort
    current = @live_grants.fetch(forum.id, [])
    return :already if forum.access_mode == "groups" && current == proposed
    return :destination_conflict unless forum.access_mode == "staff" && (current.empty? || current == proposed)
    return :descendant_scope unless descendants_held?(forum)
    :ready
  end

  def valid_rights?(data)
    (!data["can_read"] || data["can_view"]) &&
      (!%w[can_create_topic can_reply can_edit can_moderate].any? { |right| data[right] } || data["can_read"])
  end

  def trusted_group?(source_group)
    local = @group_map.fetch(source_group).local_id
    members = @source_members[source_group]
    expected = members.map { |id| @member_map.fetch(id).local_id }.sort
    @group_refs_counts[local] == 1 && @current_memberships.fetch(local, []).sort == expected && members.all? { |id| trusted_member?(id) }
  end

  def trusted_member?(source_member)
    ref = @member_map.fetch(source_member)
    state = @member_state[ref.local_id]
    return false unless state && @member_refs_counts[ref.local_id] == 1
    status, claimed, closed, staff, suspended, no_password, = state
    return false unless status == "active" && !closed && !staff
    ref.kind == "claimed_author" ? claimed : !claimed && suspended && no_password
  end

  def tree_matches?(id, forum)
    original_parent = @policies.fetch(id)["parent_id"]
    forum.parent_id == @forum_map[original_parent]&.local_id && @category_ids.include?(forum.category_id)
  end

  def parents_match?(id)
    seen = Set.new([id])
    parent = @policies[id]["parent_id"]
    while parent
      return false unless seen.add?(parent) && base_status(parent, @forums.fetch(@forum_map.fetch(parent).local_id)) == :already
      parent = @policies[parent]["parent_id"]
    end
    true
  end

  def descendants_held?(forum)
    seen = Set.new([forum.id])
    pending = @children.fetch(forum.id, []).dup
    until pending.empty?
      child = pending.pop
      source_id = @source_by_local[child.id]
      return false unless seen.add?(child.id) && source_id && child.access_mode == "staff" && tree_matches?(source_id, child)
      pending.concat(@children.fetch(child.id, []))
    end
    true
  end

  def effective_source_rights(id, member)
    rights = RIGHTS.dup
    while id
      local = @source_grants[id].filter_map do |row|
        next unless @member_groups[member].include?(row["group"])
        RIGHTS.select { |right| row.dig("data", right) }
      end.flatten.uniq
      rights &= local
      id = @policies[id]["parent_id"]
    end
    rights.include?("can_read") ? rights : rights & ["can_view"]
  end
end
