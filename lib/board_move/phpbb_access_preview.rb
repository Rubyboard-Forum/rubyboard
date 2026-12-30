module BoardMove
  # Read-only interpretation of the original board, never a RubyBoard permission check.
  class PhpbbAccessPreview
    class Incomplete < StandardError; end

    ANONYMOUS = 1
    TABLES = %w[forums groups user_group acl_options acl_roles acl_roles_data acl_users acl_groups banlist].freeze
    TYPES = { "groups" => "access_group", "user_group" => "access_member", "banlist" => "access_ban" }.freeze

    def initialize(engine:, rows:, tables:)
      @engine = engine
      raise Incomplete unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
      raise Incomplete unless tables.is_a?(Hash) && rows.is_a?(Array)
      by_table = rows.group_by do |row|
        raise Incomplete unless row.is_a?(Hash) && row["data"].is_a?(Hash)
        row.fetch("table")
      end
      # Older captures have no user_type rows. The presence of either new
      # field distinguishes those archives from a truncated current one.
      @legacy = !by_table.key?("users") && by_table.fetch("forums", []).none? { |r| r.fetch("data").key?("forum_password_required") }
      (TABLES + (@legacy ? [] : ["users"])).each do |name|
        records = by_table.fetch(name, [])
        raise Incomplete unless number(tables.fetch(name)) == records.length
        validate_rows(records, TYPES.fetch(name, "access_rule"))
      end

      @forums = index(by_table, "forums", "forum_id")
      @users = index(by_table, "users", "user_id")
      @groups = index(by_table, "groups", "group_id")
      @options = index(by_table, "acl_options", "auth_option_id")
      @names = {}
      @options.each_value do |option|
        name = option["auth_option"]
        raise Incomplete unless name.is_a?(String) && !@names.key?(name)
        @names[name] = option
      end
      @roles = index(by_table, "acl_roles", "role_id")
      @role_data = group(by_table, "acl_roles_data", "role_id")
      @memberships = group(by_table, "user_group", "user_id")
      @personal = assignments(by_table, "acl_users", "user_id")
      @shared = assignments(by_table, "acl_groups", "group_id")
      @bans = by_table.fetch("banlist", [])
      @ready = true
    rescue Incomplete, KeyError
      @ready = false
    end

    def rights(member:, forum:)
      raise Incomplete unless @ready
      user = member.nil? ? ANONYMOUS : number(member, min: 1)
      forum = number(forum, min: 1)
      target = @forums.fetch(forum)
      notes = []
      type = account(user, notes)
      return uniform(false, [:inactive]) if type == 1
      if type == 3
        notes << :staff
      elsif (decision = ban_decision(user, notes))
        return uniform(decision == :blocked && !@legacy ? false : nil, notes)
      end

      path = ancestors(forum)
      groups = memberships(user)
      global = settings(user, groups, 0)
      local = settings(user, groups, forum)
      allowed = ->(name) { permitted?(name, global, local) }
      if (global.keys | local.keys).any? { |name| name.start_with?("m_", "a_") && allowed.call(name) }
        notes << :staff
      end

      # A hidden ancestor removes the branch from the index. Direct read
      # permission is evaluated on the target alone in viewtopic.php.
      view = allowed.call("f_list") && path.all? do |id|
        permitted?("f_list", global, settings(user, groups, id))
      end
      if number(target["forum_type"], max: 2) != 1
        return uniform(false, notes | [:non_posting]).merge(view: view)
      end

      read = allowed.call("f_read")
      if !target.key?("forum_password_required")
        notes << :password_unknown
      elsif flag(target["forum_password_required"])
        notes << :password
        read = nil if read
      end

      locked = flag(target["forum_status"])
      notes << :locked if locked
      mod_edit = allowed.call("m_edit")
      # phpBB 3.3 uses m_lock on direct replies, not the quote action.
      mod_reply = @engine == "phpbb33" ? allowed.call("m_lock") : mod_edit
      create = allowed.call("f_post") && (!locked || mod_edit) && read
      reply = allowed.call("f_reply") && (!locked || mod_reply) && read
      edit = user != ANONYMOUS && (mod_edit || (!locked && allowed.call("f_edit"))) && read
      notes << :approval if (create || reply) && !allowed.call("f_noapprove")
      { view: view, read: read, create_topic: create, reply: reply, edit: edit, notes: notes.uniq }
    rescue Incomplete, KeyError
      uniform(nil, [:incomplete])
    end

    private

    def uniform(value, notes)
      { view: value, read: value, create_topic: value, reply: value, edit: value, notes: notes }
    end

    def number(value, min: 0, max: 2**63 - 1)
      value = value.to_i if value.is_a?(String) && value.ascii_only? && /\A(?:-1|[0-9]{1,19})\z/.match?(value)
      raise Incomplete unless value.is_a?(Integer) && value.between?(min, max)
      value
    end

    def flag(value) = number(value, max: 1) == 1

    def validate_rows(records, type)
      records.each do |row|
        data = row.fetch("data")
        raise Incomplete unless row["type"] == type && data.is_a?(Hash)
        case type
        when "access_group"
          raise Incomplete unless row["id"] == number(data["group_id"])
        when "access_member"
          raise Incomplete unless row["active"] == !flag(data["user_pending"])
        when "access_ban"
          raise Incomplete unless row["member"] == number(data["ban_userid"]) && [true, false].include?(row["active"])
        end
        %w[member group forum].each do |key|
          raw = key == "member" ? "user_id" : "#{key}_id"
          raise Incomplete if row.key?(key) && data.key?(raw) && row[key] != number(data[raw])
        end
      end
    end

    def index(tables, name, key)
      tables.fetch(name, []).each_with_object({}) do |row, result|
        data = row.fetch("data")
        id = number(data[key], min: 1)
        raise Incomplete if result.key?(id)
        result[id] = data
      end
    end

    def group(tables, name, key)
      tables.fetch(name, []).map { |r| r.fetch("data") }.group_by { |d| number(d[key], min: 1) }
    end

    def assignments(tables, name, key)
      group(tables, name, key).transform_values do |rows|
        rows.group_by { |row| number(row["forum_id"]) }
      end
    end

    def account(user, notes)
      if @legacy
        raise Incomplete unless @memberships.key?(user) || @personal.key?(user)
        notes << :account_unknown
        return
      end
      type = number(@users.fetch(user)["user_type"], max: 3)
      # USER_IGNORE includes bots. Only the reserved guest ID is simulated.
      raise Incomplete unless (user == ANONYMOUS) == (type == 2)
      type
    end

    # No request context or address matching. The snapshot's active flag
    # already includes the capture-time cutoff for positive restrictions.
    def ban_decision(user, notes)
      blocked = exception = context = false
      @bans.each do |row|
        data = row.fetch("data")
        exclusion = flag(data["ban_exclude"])
        if row["member"] == user
          if exclusion
            return if row["ends"] == 0
            exception = true
          end
          blocked ||= row["active"]
        elsif row["member"] == 0 && (exclusion || row["active"])
          context = true
          exception ||= exclusion
        end
      end
      notes << :ban_context if context || (blocked && exception)
      return unless blocked
      if exception
        :uncertain
      else
        notes << :banned
        :blocked
      end
    end

    def ancestors(forum)
      seen = { forum => true }
      path = []
      while (parent = number(@forums.fetch(forum)["parent_id"])).positive?
        raise Incomplete if seen[parent]
        seen[parent] = true
        path << parent
        forum = parent
      end
      path
    end

    def memberships(user)
      @memberships.fetch(user, []).filter_map do |row|
        next if flag(row["user_pending"])
        id = number(row["group_id"], min: 1)
        group = @groups.fetch(id)
        next if flag(row["group_leader"]) && flag(group["group_skip_auth"])
        id
      end
    end

    def permitted?(name, global, local)
      option = @names.fetch(name)
      (flag(option["is_global"]) && global[name] == 1) || (flag(option["is_local"]) && local[name] == 1)
    end

    def each_setting(rows)
      rows&.each do |row|
        role = number(row["auth_role_id"])
        if role.zero?
          yield option_name(row), setting(row), true
        else
          prefix = @roles.fetch(role).fetch("role_type")
          @role_data.fetch(role).each do |item|
            name = option_name(item)
            raise Incomplete unless prefix.is_a?(String) && !prefix.empty? && name.start_with?(prefix)
            yield name, setting(item), false
          end
        end
      end
    end

    def option_name(row)
      @options.fetch(number(row["auth_option_id"], min: 1)).fetch("auth_option")
    end

    def setting(row) = number(row["auth_setting"], min: -1, max: 1)

    # User-specific entries override that user's role. A group NEVER (0)
    # beats any YES (1), including a personal grant. NO (-1) adds no grant.
    def settings(user, groups, forum)
      roles, direct = {}, {}
      each_setting(@personal.dig(user, forum)) do |name, value, explicit|
        target = explicit ? direct : roles
        raise Incomplete if target.key?(name) && target[name] != value
        target[name] = value
      end
      result = roles.merge(direct)
      groups.each do |group|
        each_setting(@shared.dig(group, forum)) do |name, value, _|
          result[name] = value unless result[name] == 0 || value == -1
        end
      end
      result
    end
  end
end
