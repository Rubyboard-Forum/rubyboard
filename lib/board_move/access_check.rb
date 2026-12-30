require "set"

module BoardMove
  # Run before releasing forums or claiming accounts. Compare original
  # evidence with actual assignments on the stopped RubyBoard copy.
  # Native rules remain evidence. This never evaluates or applies a rule.
  class AccessCheck
    def initialize(path, source:)
      @package = Package.new(path)
      @source = source
      @counts = Hash.new(0)
      @review = Hash.new(0)
      @differences = Hash.new(0)
      @memberships = Set.new
      @assignments = AccessRecord::Memberships.new
      @candidates = {}
      @evidence = []
      @snapshot_rows = {}
    end

    def run
      ApplicationRecord.transaction do
        receipt = MoveReceipt.find_by(source: @source)
        raise Invalid, "No private move receipt for this source" unless receipt
        load_references
        @package.each { |row| compare(row) }
        unless @package.approval == receipt.checksum && @package.engine == receipt.engine
          raise Invalid, "Use the exact original package for this source"
        end
        check_batch
        difference(:extra_records, records.where("position >= ?", @counts[:records]).count)
        check_archives
        check_hold
        check_memberships
        { ok: @differences.empty?, checked: @counts, review: @review, differences: @differences }
      end
    end

    private

    def records = ImportedAccessRecord.where(source: @source)

    def load_references
      @refs = ImportReference.where(source: @source)
      @groups = references("group")
      @forums = references("forum")
      @accounts = references(%w[author claimed_author])
      @identities = ArchiveIdentity.where(member_id: @refs.where(kind: %w[author claimed_author]).select(:local_id))
        .pluck(:member_id, :status).to_h
      difference(:claimed_accounts, @refs.where(kind: "claimed_author").count)
    end

    def references(kind)
      rows = @refs.where(kind: kind).pluck(:original_id, :local_id)
      difference(:duplicate_references, rows.size - rows.to_h.size)
      difference(:shared_targets, rows.size - rows.map(&:last).uniq.size)
      rows.to_h
    end

    def compare(row)
      case row.fetch("type")
      when "member"
        id = @accounts[row.fetch("id")]
        if !@identities.key?(id)
          difference(:missing_identities)
        elsif !valid_status?(row["status"], @identities[id])
          difference(:identity_status)
        end
        @counts[:identities] += 1
      when "branch"
        difference(:missing_forum_links) unless @forums.key?(row.fetch("id"))
      when "history"
        part = row.fetch("record")
        if part["kind"] == AccessSnapshot::KIND
          @snapshot_rows[part.values_at("origin", "id")] = Digest::SHA256.digest(JSON.generate(part))
          if part["id"] == 1
            @counts[:snapshots] += 1
            @counts[:archived_records] += part.fetch("data").fetch("count")
          end
        end
      when *AccessRecord::KINDS
        @evidence << row
        check_batch if @evidence.size >= 250
      end
    end

    def check_archives
      ImportedHistory.where(source: @source, kind: AccessSnapshot::KIND).find_each(batch_size: 8) do |part|
        digest = @snapshot_rows.delete([part.origin, part.original_id])
        if !digest
          difference(:extra_snapshot_parts)
        elsif part.original_table != AccessSnapshot::TABLE || part.expires_at || part.occurred_at ||
            HistoryRecord::LINKS.any? { |key| part["#{key}_id"] } ||
            Digest::SHA256.digest(part.payload) != digest || JSON.parse(part.payload)["engine"] != part.engine
          difference(:changed_snapshot_parts)
        end
      end
      difference(:missing_snapshot_parts, @snapshot_rows.size)
    end

    def valid_status?(original, actual)
      original == actual || (actual == "restricted" && %w[active unknown].include?(original))
    end

    def check_batch
      return if @evidence.empty?
      start = @counts[:records]
      saved = records.where(position: start...(start + @evidence.size)).index_by(&:position)
      @evidence.each_with_index do |row, index|
        record = saved[start + index]
        if record.nil?
          difference(:missing_records)
        elsif record.kind != row.fetch("type") || record.fields != row
          difference(:changed_records)
        end
        AccessRecord.validate!(row)
        check_links(row, record)
        @counts[:records] += 1
      end
      @evidence.clear
    end

    def check_links(row, record)
      group = @groups[row["type"] == "access_group" ? row.fetch("id") : row["group"]]
      member = @accounts[row["member"]]
      member = nil unless @identities.key?(member)
      forum = @forums[row["forum"]]
      if record && [group, member, forum] != [record.local_group_id, record.local_member_id, record.local_forum_id]
        difference(:changed_links)
      end

      case row["type"]
      when "access_group"
        difference(:missing_group_links) unless group
      when "access_member"
        @assignments.add(row)
        if !row["active"]
          @review[:inactive_memberships] += 1
        elsif row["group"].zero?
          @review[:implicit_audiences] += 1
        elsif !group || !member
          @review[:unmapped_memberships] += 1
        else
          @candidates[[group, member]] = row.slice("member", "group")
        end
      when "access_ban"
        @review[:restrictions] += 1
        if member && AccessRecord.active_direct_ban?(row) && @identities[member] == "active"
          difference(:missing_account_holds)
        end
      when "access_rule"
        @review[:rules] += 1
      end
    end

    def check_hold
      forums = Forum.where(id: @refs.where(kind: "forum").select(:local_id))
      @counts[:forums] = forums.count
      difference(:missing_forums, @forums.size - @counts[:forums])
      difference(:released_forums, forums.where.not(access_mode: "staff").count)
      @counts[:groups] = Group.where(id: group_ids).count
      source_records = Enumerator.new do |stream|
        records.find_each(batch_size: 250) { |record| stream << record.fields }
      end
      StaffReview.new(source_records).member_ids.each do |original_id|
        difference(:missing_staff_holds) if @identities[@accounts[original_id]] == "active"
      end
      difference(:missing_groups, @groups.size - @counts[:groups])
      grants = ForumGrant.where(forum_id: forums.select(:id)).or(ForumGrant.where(group_id: group_ids))
      difference(:unexpected_grants, grants.count)
      accounts = Member.where(id: account_ids)
      @counts[:accounts] = accounts.count
      difference(:missing_accounts, @accounts.size - @counts[:accounts])
      disabled = accounts.restricted.where(role: "member", suspended_until: nil, password_digest: nil,
        verified_at: nil, email: nil, email_less_status: nil)
      difference(:changed_accounts, @counts[:accounts] - disabled.count)
    end

    def check_memberships
      @candidates.each do |pair, source|
        if @assignments.include?(source)
          @memberships << pair
        else
          @review[:conflicting_memberships] += 1
        end
      end
      @counts[:memberships] = @memberships.size
      assigned = Membership.where(group_id: group_ids).or(Membership.where(member_id: account_ids))
      assigned.in_batches do |batch|
        batch.pluck(:group_id, :member_id).each do |pair|
          difference(:additional_memberships) unless @memberships.delete?(pair)
        end
      end
      difference(:missing_memberships, @memberships.size)
    end

    def account_ids = @refs.where(kind: %w[author claimed_author]).select(:local_id)
    def group_ids = @refs.where(kind: "group").select(:local_id)

    def difference(reason, count = 1)
      @differences[reason] += count if count.positive?
    end
  end
end
