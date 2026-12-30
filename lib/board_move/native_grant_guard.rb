module BoardMove
  # Run inside the destination write transaction after allocating every native
  # account, group and forum ID, before creating our own ACLs or memberships.
  # Native schemas can retain references to rows deleted by an older operator
  # or engine. Reusing an ID must never attach those permissions to our import.
  class NativeGrantGuard
    MAX_ID = 2**63 - 1
    BATCH = 500
    ERROR = "Stale native privilege or membership reference; reconcile the offline copy before importing".freeze

    PHPBB = {
      "acl_users" => { members: "user_id", forums: "forum_id" },
      "acl_groups" => { groups: "group_id", forums: "forum_id" },
      "user_group" => { members: "user_id", groups: "group_id" },
      "moderator_cache" => { members: "user_id", groups: "group_id", forums: "forum_id" },
      "forums_access" => { members: "user_id", forums: "forum_id" },
      "banlist" => { members: "ban_userid" },
      "users" => { groups: "group_id" }
    }.freeze
    MYBB = {
      "forumpermissions" => { groups: "gid", forums: "fid" },
      "moderators" => { forums: "fid" },
      "groupleaders" => { members: "uid", groups: "gid" },
      "joinrequests" => { members: "uid", groups: "gid" },
      # An expired ban can restore these former groups at the next login.
      "banned" => { members: "uid", groups: %w[gid oldgroup] },
      "promotions" => { groups: "newusergroup" },
      "users" => { groups: "usergroup" }
    }.freeze
    MYBB_LISTS = { "users" => "additionalgroups", "banned" => "oldadditionalgroups", "promotions" => "originalusergroup" }.freeze

    def initialize(db, engine)
      raise Invalid, "Unsupported native privilege profile" unless %w[phpbb30 phpbb31 phpbb32 phpbb33 mybb18].include?(engine)
      @db, @engine, @columns = db, engine, {}
    end

    # The caller includes these present tables in its InnoDB preflight. A
    # sparse schema can lack a feature entirely; no query assumes it exists.
    def tables
      names = references.filter_map do |table, fields|
        table if fields.values.flatten.any? { |column| columns(table).include?(column) }
      end
      if mybb?
        names << "moderators" if columns("moderators").include?("id")
        names << "adminoptions" if columns("adminoptions").include?("uid")
        MYBB_LISTS.each { |table, column| names << table if columns(table).include?(column) }
      end
      names.uniq
    end

    def check!(forums:, groups:, members:)
      ids = { forums: validated_ids(forums), groups: validated_ids(groups), members: validated_ids(members) }
      references.each do |table, fields|
        fields.each do |kind, names|
          Array(names).each { |column| reject_ids!(table, column, ids.fetch(kind)) }
        end
      end
      if mybb?
        check_mybb_moderators!(ids)
        # MyBB stores user ACP permissions under positive IDs and group ACP
        # permissions under negative IDs. UID zero is the default policy.
        reject_ids!("adminoptions", "uid", ids[:members])
        reject_ids!("adminoptions", "uid", ids[:groups].map { |id| -id })
        MYBB_LISTS.each { |table, column| reject_group_lists!(table, column, ids[:groups]) }
        check_new_members!(ids[:members], "uid", "usergroup", 7, extra: "additionalgroups")
      else
        check_new_members!(ids[:members], "user_id", "group_id", 0)
      end
      true
    end

    private

    def mybb? = @engine == "mybb18"
    def references = mybb? ? MYBB : PHPBB

    def validated_ids(values)
      unless values.is_a?(Array) && values.all? { |id| id.is_a?(Integer) && id.between?(1, MAX_ID) }
        raise Invalid, "Invalid allocated native identities"
      end
      values.uniq
    end

    def columns(table)
      @columns[table] ||= if @db.table_names.include?(table)
        @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='{prefix}#{table}'").rows.flatten
      else
        []
      end
    end

    def reject_match!(table, predicate)
      raise Invalid, ERROR if @db.query("SELECT 1 FROM {prefix}#{table} WHERE #{predicate} LIMIT 1 FOR UPDATE").rows.any?
    end

    def reject_ids!(table, column, ids, condition: nil)
      return if ids.empty? || !columns(table).include?(column)
      ids.each_slice(BATCH) do |batch|
        predicate = "`#{column}` IN (#{batch.join(',')})"
        predicate += " AND (#{condition})" if condition
        reject_match!(table, predicate)
      end
    end

    def check_mybb_moderators!(ids)
      return unless columns("moderators").include?("id")
      if columns("moderators").include?("isgroup")
        reject_ids!("moderators", "id", ids[:members], condition: "isgroup=0")
        reject_ids!("moderators", "id", ids[:groups], condition: "isgroup=1")
        # If a malformed row's namespace can't be established, reject it
        # only when its numeric subject overlaps an allocated identity.
        reject_ids!("moderators", "id", ids[:members] | ids[:groups], condition: "isgroup IS NULL OR isgroup NOT IN (0,1)")
      else
        reject_ids!("moderators", "id", ids[:members] | ids[:groups])
      end
    end

    def reject_group_lists!(table, column, groups)
      return if groups.empty? || !columns(table).include?(column)
      # MyBB stores extra groups as comma-separated integers; some native
      # callers cast the tokens to numbers. Match complete decimal prefixes,
      # allowing leading whitespace, zeroes and signs on malformed records.
      # A group 2 does not match the ordinary group 20.
      groups.each_slice(BATCH) do |batch|
        pattern = "(^|,)[[:space:]]*[+-]?0*(#{batch.join('|')})([^0-9]|$)"
        reject_match!(table, "`#{column}` REGEXP '#{pattern}'")
      end
    end

    def check_new_members!(members, key, primary, neutral, extra: nil)
      return if members.empty? || !columns("users").include?(key)
      unexpected = []
      unexpected << "(`#{primary}` IS NULL OR `#{primary}`<>#{neutral})" if columns("users").include?(primary)
      unexpected << "COALESCE(`#{extra}`,'')<>''" if extra && columns("users").include?(extra)
      return if unexpected.empty?
      reject_ids!("users", key, members, condition: unexpected.join(" OR "))
    end
  end
end
