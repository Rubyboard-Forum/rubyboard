require_relative "access_record"
require_relative "native_ban_plan"

module BoardMove
  class NativeAccessTarget
    attr_reader :aliases, :groups
    attr_writer :protected_forums

    def initialize(db, engine)
      @db, @engine = db, engine
      @records, @groups, @aliases, @columns = [], {}, {}, {}
      @memberships = AccessRecord::Memberships.new
    end

    def add(row)
      @records << AccessRecord.validate!(row)
      @memberships.add(row)
    end

    def archive!(history)
      history.save_access_snapshot(@records) if @records.any?
    end

    def verify_destination!
      missing = hold_tables - @db.table_names
      raise Invalid, "Missing access tables: #{missing.join(', ')}" if missing.any?

      ready = if phpbb?
        options = @db.query("SELECT auth_option FROM {prefix}acl_options WHERE is_local=1 AND auth_option IN ('f_list','f_read')").rows.flatten
        columns("forums").include?("forum_password") && options.sort == %w[f_list f_read] &&
          @db.query("SELECT 1 FROM {prefix}groups LIMIT 1").rows.any?
      elsif smf?
        columns("boards").include?("member_groups")
      else
        columns("forums").include?("password") &&
          (%w[canview canviewthreads] - columns("forumpermissions")).empty? &&
          @db.query("SELECT 1 FROM {prefix}usergroups WHERE gid=1").rows.any?
      end
      raise Invalid, "Cannot verify private forum protection. Check the installed access schema" unless ready
    end

    def tables
      result = hold_tables + grant_guard.tables
      if @records.any? { |row| row["type"] == "access_group" }
        result << group_table
        result << "user_group" if phpbb?
        result << (smf? ? "members" : "users") unless phpbb?
      end
      result.concat(ban_tables) if ban_plan.restrictions.any? && ban_schema?
      result.uniq
    end

    def apply!(members:, forums:, issues:)
      @records.select { |row| row["type"] == "access_group" }.each { |row| add_group(row) }
      ids = @protected_forums || forums.values
      subjects = { forums: ids, groups: @groups.values, members: members.values }
      grant_guard.check!(**subjects) unless smf?
      hold_forums(ids)
      grant_guard.check!(**subjects) if smf?
      memberships = @records.select { |row| row["type"] == "access_member" && row["active"] && @memberships.include?(row) }
      memberships.group_by { |row| row["member"] }.each do |old, rows|
        member = members[old]
        groups = rows.filter_map { |row| @groups[row["group"]] }.uniq.sort
        # All groups are newly created, with no inherited privileged grants.
        assign_groups(member, groups) if member && groups.any?
      end
      issues.concat(ban_plan.issues)
      ban_plan.restrictions.each do |restriction|
        row = restriction.row
        member = members[row["member"]]
        next unless member
        if ban_schema?
          direct_ban(member, row, restriction.flags, issues)
        else
          issues << { "kind" => "access_ban", "id" => row["member"], "reason" => "unsupported destination ban schema; account remains disabled" }
        end
      end
      @records.each do |row|
        next if row["type"] == "access_group"
        applied = (row["type"] == "access_member" && row["active"] && @memberships.include?(row) &&
          members.key?(row["member"]) && @groups.key?(row["group"]))
        next if applied
        issues << { "kind" => row["type"], "id" => (row["forum"] || row["member"] || row["group"] || 0), "reason" => "source access evidence retained in private package for owner review" }
      end
    end

    private

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")
    def group_table = phpbb? ? "groups" : smf? ? "membergroups" : "usergroups"
    def group_label = phpbb? ? "group_name" : smf? ? "group_name" : "title"

    def grant_guard
      @grant_guard ||= if smf?
        require_relative "smf_access_guard"
        SmfAccessGuard.new(@db, @engine)
      else
        require_relative "native_grant_guard"
        NativeGrantGuard.new(@db, @engine)
      end
    end

    def hold_tables
      if phpbb?
        %w[acl_options acl_groups groups]
      elsif smf?
        %w[boards membergroups]
      else
        %w[forumpermissions usergroups]
      end
    end

    def hold_forums(ids)
      return if ids.empty?
      if phpbb?
        groups = @db.query("SELECT group_id FROM {prefix}groups ORDER BY group_id").rows.flatten
        options = @db.query("SELECT auth_option_id FROM {prefix}acl_options WHERE is_local=1 ORDER BY auth_option_id").rows.flatten
        ids.each do |forum|
          groups.each do |group|
            options.each do |option|
              # ACL_NEVER (0) wins over ACL_YES from another group. A local
              # lack of an allow is insufficient if a global role allows it.
              @db.insert("acl_groups", group_id: group, forum_id: forum, auth_option_id: option,
                auth_role_id: 0, auth_setting: 0)
            end
          end
        end
      elsif smf?
        # Empty member_groups already denies ordinary access. On schemas with
        # explicit denies, additionally hold every known group where it fits.
        ids.each { |forum| @db.update("boards", "id_board", forum, member_groups: "") }
        if columns("boards").include?("deny_member_groups")
          groups = @db.query("SELECT id_group FROM {prefix}membergroups ORDER BY id_group").rows.flatten
          denied = ([-1, 0] + groups).uniq.join(",")
          if denied.length <= 255
            ids.each { |forum| @db.update("boards", "id_board", forum, deny_member_groups: denied) }
          end
        end
      else
        groups = @db.query("SELECT gid FROM {prefix}usergroups ORDER BY gid").rows.flatten
        fields = columns("forumpermissions").grep(/\A(?:can|mod)/).to_h { |name| [name.to_sym, 0] }
        ids.each do |forum|
          groups.each do |group|
            @db.insert("forumpermissions", **fields, fid: forum, gid: group)
          end
        end
      end
    end

    def add_group(row)
      id = row.fetch("id")
      raise Invalid, "Repeated imported group #{id}" if @groups.key?(id)
      base = AccessRecord.safe_group_name(row, 60).gsub(/[&"']/, " ").rstrip
      name = base
      n = 1
      while @db.query("SELECT 1 FROM {prefix}#{group_table} WHERE LOWER(#{group_label})=CONVERT(X'#{name.downcase.unpack1('H*')}' USING utf8mb4) LIMIT 1 FOR UPDATE").rows.any?
        n += 1
        name = "#{base} (#{n})"
      end
      fields = if phpbb?
        { group_name: name, group_desc: "", group_type: 2, group_legend: 0, group_skip_auth: 0 }
      elsif smf?
        { group_name: name, description: "", icons: "", min_posts: -1, hidden: 2, group_type: 0, id_parent: -2 }
      else
        # MyBB has many boolean rights. Explicitly turn all present capability
        # and moderator columns off as well as avoiding its special groups.
        disabled = columns(group_table).grep(/\A(?:can|is(?:supermod|bannedgroup)|mod).*\z/).to_h { |key| [key.to_sym, 0] }
        disabled.merge(title: name, description: "", namestyle: "{username}", disporder: 0, type: 2,
          isbannedgroup: 0, issupermod: 0, cancp: 0, showforumteam: 0)
      end
      @groups[id] = @db.insert(group_table, existing_fields(group_table, fields))
      if (smf? && @groups[id] <= 3) || (!smf? && !phpbb? && @groups[id] <= 7)
        raise Invalid, "Native installer groups are missing. Restore the stock groups before importing"
      end
      @aliases[id] = name
    end

    def assign_groups(member, groups)
      if phpbb?
        occupied = @db.query("SELECT group_id FROM {prefix}user_group WHERE user_id=#{Integer(member)} FOR UPDATE").rows.flatten
        (groups - occupied).each do |group|
          @db.insert("user_group", group_id: group, user_id: member, group_leader: 0, user_pending: 0)
        end
        return
      end

      table, key, column = smf? ? %w[members id_member additional_groups] : %w[users uid additionalgroups]
      row = @db.query("SELECT #{column} FROM {prefix}#{table} WHERE #{key}=#{Integer(member)} FOR UPDATE").rows.first
      raise Invalid, "Missing imported account" unless row
      existing = row.first.to_s.split(",").map(&:strip)
      raise Invalid, "Unrecognized destination memberships" unless existing.all? { |id| /\A\d+\z/.match?(id) }
      joined = (existing.map(&:to_i) | groups).join(",")
      @db.update(table, key, member, column.to_sym => joined)
      saved = @db.query("SELECT #{column} FROM {prefix}#{table} WHERE #{key}=#{Integer(member)}").rows.dig(0, 0)
      raise Invalid, "Incomplete destination memberships" unless saved == joined
    end

    def ban_plan
      if @ban_plan_length != @records.length
        @ban_plan = NativeBanPlan.new(@records, @engine)
        @ban_plan_length = @records.length
      end
      @ban_plan
    end

    def ban_tables
      phpbb? ? %w[banlist] : smf? ? %w[ban_groups ban_items] : %w[banned usergroups users]
    end

    def ban_schema?
      return @ban_schema if defined?(@ban_schema)
      @ban_schema = if phpbb?
        (%w[ban_userid ban_start ban_end ban_exclude ban_ip ban_email] - columns("banlist")).empty?
      elsif smf?
        (%w[id_ban_group ban_time expire_time cannot_access cannot_login cannot_post cannot_register] - columns("ban_groups")).empty? &&
          (%w[id_ban_group id_member hostname email_address] - columns("ban_items")).empty? &&
          smf_ip_fields &&
          @db.query("SELECT 1 FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}ban_groups' AND COLUMN_NAME='expire_time' AND IS_NULLABLE='YES' AND (COLUMN_DEFAULT IS NULL OR COLUMN_DEFAULT='NULL')").rows.any?
      else
        (%w[uid gid oldgroup oldadditionalgroups olddisplaygroup admin dateline bantime lifted] - columns("banned")).empty? &&
          (%w[gid isbannedgroup] + NativeBanPlan::MYBB_DENIES - columns("usergroups")).empty? &&
          columns("users").include?("uid")
      end
    end

    def smf_ip_fields
      return @smf_ip_fields if defined?(@smf_ip_fields)
      legacy = NativeBanPlan::LEGACY_IP
      names = columns("ban_items")
      modern = %w[ip_low ip_high]
      if (legacy - names).empty? && (modern & names).empty?
        return @smf_ip_fields = legacy
      end
      nullable_defaults = @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}ban_items' AND IS_NULLABLE='YES' AND (COLUMN_DEFAULT IS NULL OR COLUMN_DEFAULT='NULL')").rows.flatten
      @smf_ip_fields = if (modern - nullable_defaults).empty?
        if (legacy - names).empty?
          legacy
        elsif (legacy & names).empty?
          []
        end
      end
    end

    def direct_ban(member, row, flags, issues)
      starts = row.fetch("starts", 0)
      ends = row.fetch("ends", 0)
      reason = "Imported account restriction; review source record"
      if phpbb?
        @db.insert("banlist", existing_fields("banlist", { ban_userid: member, ban_start: starts, ban_end: ends,
          ban_exclude: 0, ban_reason: reason, ban_give_reason: "", ban_ip: "", ban_email: "" }))
      elsif smf?
        fields = { name: "Imported ban", ban_time: starts, reason: reason, notes: "" }.merge(flags.transform_keys(&:to_sym))
        fields[:expire_time] = ends if ends.positive?
        id = @db.insert("ban_groups", existing_fields("ban_groups", fields))
        @db.insert("ban_items", { id_ban_group: id, id_member: member, hostname: "", email_address: "" }.merge(smf_ip_fields.to_h { |key| [key.to_sym, 0] }))
      else
        denies = NativeBanPlan::MYBB_DENIES.map { |key| "#{key}=0" }.join(" AND ")
        banned_group = @db.query("SELECT gid FROM {prefix}usergroups WHERE isbannedgroup=1 AND #{denies} ORDER BY gid LIMIT 1").rows.dig(0, 0)
        unless banned_group
          issues << { "kind" => "access_ban", "id" => row["member"], "reason" => "no native ban group; account remains disabled" }
          return
        end
        @db.insert("banned", existing_fields("banned", { uid: member, gid: banned_group, oldgroup: 7,
          oldadditionalgroups: "", olddisplaygroup: 0, admin: 0, dateline: starts, bantime: ends.zero? ? "---" : "0",
          lifted: ends, reason: reason }))
        # The imported account is already assigned an inactive group by the
        # account bridge. Do not assign new rights or an existing native role.
      end
    end

    def columns(table)
      @columns[table] ||= @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' ORDER BY ordinal_position").rows.map(&:first)
    end

    def existing_fields(table, fields)
      names = columns(table)
      fields.select { |name, _| names.include?(name.to_s) }
    end
  end
end
