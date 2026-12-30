require "set"

module BoardMove
  # SMF authorizes by numeric IDs, including orphaned references left by an
  # incomplete restore or a manual delete. New AUTO_INCREMENT IDs can make
  # such rows active again. Check the destination before assigning memberships
  # instead of relying on the absence of an existing member/group/board row.
  class SmfAccessGuard
    STOCK_TABLES = %w[boards membergroups members permissions board_permissions board_permissions_view
      moderators moderator_groups group_moderators settings subscriptions log_subscribed log_group_requests ban_items].freeze
    STAFF_PERMISSIONS = %w[admin_forum manage_boards manage_permissions manage_membergroups manage_bans
      manage_attachments manage_smileys edit_news access_mod_center moderate_forum moderate_board approve_posts issue_warning].freeze

    def initialize(db, engine)
      raise Invalid, "Unsupported SMF access guard" unless %w[smf20 smf21].include?(engine)
      @db = db
      @columns = {}
    end

    def tables = STOCK_TABLES & @db.table_names

    def check!(forums:, groups:, members:)
      [forums, groups, members].each do |ids|
        reject! unless ids.is_a?(Array) && ids.all? { |id| id.is_a?(Integer) && id.positive? } && ids.uniq.size == ids.size
      end
      # Native permission tables store signed SMALLINT group identifiers.
      # IDs 1, 2 and 3 are stock staff roles.
      reject! unless groups.all? { |id| id.between?(4, 32_767) }
      fresh_rows!("membergroups", "id_group", groups, { "id_parent" => -2, "group_type" => 0, "min_posts" => -1, "hidden" => 2 })
      fresh_rows!("members", "id_member", members, { "id_group" => 0, "id_post_group" => 0, "additional_groups" => "", "is_activated" => 10 })
      fresh_rows!("boards", "id_board", forums, { "member_groups" => "" })

      %w[permissions board_permissions moderator_groups group_moderators log_group_requests subscriptions].each do |table|
        reject_reference!(table, "id_group", groups)
      end
      reject_reference!("membergroups", "id_parent", groups)
      %w[id_group id_post_group].each { |column| reject_reference!("members", column, groups) }
      reject_list_reference!("members", "id_member", "additional_groups", groups)
      reject_list_reference!("boards", "id_board", "member_groups", groups)
      # hold_forums may intentionally add deny-only rows to new boards.
      reject_list_reference!("boards", "id_board", "deny_member_groups", groups, exclude: forums)
      reject_view_references!(forums, groups)
      %w[moderators moderator_groups].each { |table| reject_reference!(table, "id_board", forums) }
      %w[moderators group_moderators log_group_requests log_subscribed ban_items].each do |table|
        reject_reference!(table, "id_member", members)
      end
      reject_reference!("log_subscribed", "old_id_group", groups)
      reject_list_reference!("subscriptions", "id_subscribe", "add_groups", groups)
      reject_implicit_audience! if forums.any?
      check_cached_groups!(groups, held: forums.any?)
      true
    end

    private

    def reject!
      raise Invalid, "New SMF identities or forums conflict with native access references; repair the offline copy"
    end

    def columns(table)
      @columns[table] ||= if tables.include?(table)
        @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.flatten
      else
        []
      end
    end

    def supports?(table, *names) = (names - columns(table)).empty?

    def fresh_rows!(table, key, ids, expected)
      return if ids.empty? || !supports?(table, key)
      fields = expected.keys & columns(table)
      selected = [key] + fields
      ids.each_slice(1000) do |batch|
        rows = @db.query("SELECT #{selected.join(',')} FROM {prefix}#{table} WHERE #{key} IN (#{batch.join(',')}) FOR UPDATE").rows
        reject! unless rows.map(&:first).sort == batch.sort
        reject! unless rows.all? { |row| row.drop(1) == expected.values_at(*fields) }
      end
    end

    def reject_reference!(table, column, ids, where: nil)
      return if ids.empty? || !supports?(table, column)
      ids.each_slice(1000) do |batch|
        filter = "#{column} IN (#{batch.join(',')})"
        filter += " AND (#{where})" if where
        reject! if @db.query("SELECT 1 FROM {prefix}#{table} WHERE #{filter} LIMIT 1 FOR UPDATE").rows.any?
      end
    end

    def reject_view_references!(forums, groups)
      table = "board_permissions_view"
      if supports?(table, "id_board", "deny")
        reject_reference!(table, "id_board", forums, where: "deny<>1 OR deny IS NULL")
        # Even deny-only orphan rows for a new group on an OLD board would
        # attach new access relationships to existing discussions.
        scope = forums.empty? ? nil : "id_board NOT IN (#{forums.join(',')}) OR deny<>1 OR deny IS NULL"
        reject_reference!(table, "id_group", groups, where: scope)
      else
        reject_reference!(table, "id_board", forums)
        reject_reference!(table, "id_group", groups)
      end
    end

    def reject_list_reference!(table, key, column, ids, exclude: [])
      return if ids.empty? || !supports?(table, key, column)
      wanted, omitted = ids.to_set, exclude.to_set
      after = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT #{key},#{column} FROM {prefix}#{table}
          WHERE #{key}>#{after} AND #{column}<>'' ORDER BY #{key} LIMIT 1000 FOR UPDATE
        SQL
        break if rows.empty?
        rows.each { |id, list| reject! if !omitted.include?(id) && list_mentions?(list, wanted) }
        after = rows.last.first
      end
    end

    def list_mentions?(list, wanted)
      list.to_s.split(",").any? do |item|
        # Native loadUserSettings casts group strings to integers. Consider
        # decimal prefixes and numeric notation used by different PHP versions
        # so a malformed legacy membership cannot reactivate a fresh ID.
        # Empty settings are normal and are not an audience group ID.
        next false unless item.match?(/\A\s*[+-]?(?:\d|\.\d)/)
        number = Float(item, exception: false)
        wanted.include?(item.to_i) || (number&.finite? && wanted.include?(number.to_i))
      end
    end

    def reject_implicit_audience!
      # Both guests and ordinary members are native implicit groups. Stock
      # SMF21 adds board managers to every board's access list and removes
      # their denials. Explicit staff grants to either audience are unsafe on
      # any held-forum import, including when there are no new groups.
      %w[permissions board_permissions].each do |table|
        next unless supports?(table, "id_group", "permission", "add_deny")
        permissions = STAFF_PERMISSIONS.map { |name| "'#{name}'" }.join(",")
        reject! if @db.query(<<~SQL).rows.any?
          SELECT 1 FROM {prefix}#{table} WHERE id_group IN (-1,0) AND add_deny<>0
          AND permission IN (#{permissions}) LIMIT 1 FOR UPDATE
        SQL
      end
    end

    def check_cached_groups!(groups, held:)
      return if (groups.empty? && !held) || !supports?("settings", "variable", "value")
      rows = @db.query("SELECT variable,value FROM {prefix}settings WHERE variable IN ('board_manager_groups','spider_group') FOR UPDATE").rows
      rows.each do |setting, list|
        wanted = groups.to_set
        wanted.merge([-1, 0]) if held && setting == "board_manager_groups"
        reject! if list_mentions?(list, wanted)
      end
    end
  end
end
