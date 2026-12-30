require "set"

module BoardMove
  # Reconstruct the stopped source's normal, direct-board ACL for an
  # ordinary member or guest. This is a private comparison, never a grant.
  class SmfAccessPreview
    ACTIONS = %i[view read create_topic reply edit].freeze
    SETTINGS = %w[allow_guestAccess permission_enable_deny postmod_active warning_mute warning_moderate].freeze
    SETTINGS_21 = %w[deny_boards_access board_manager_groups].freeze
    STAFF_PERMISSIONS = %w[admin_forum moderate_forum manage_boards manage_permissions manage_membergroups manage_bans
      moderate_board approve_posts modify_any modify_replies delete_any delete_replies remove_any lock_any move_any].freeze
    TABLES = { "membergroups" => "access_group", "members" => "access_member", "permissions" => "access_rule",
      "permission_profiles" => "access_rule", "board_permissions" => "access_rule", "boards" => "access_rule",
      "moderators" => "access_rule", "moderator_groups" => "access_rule", "ban_groups" => "access_ban", "ban_items" => "access_ban" }.freeze
    class Missing < StandardError; end
    class Invalid < StandardError; end

    def initialize(engine:, rows:, tables:)
      @engine = engine
      require_complete(%w[smf20 smf21].include?(engine) && rows.is_a?(Array) && tables.is_a?(Hash))
      require_valid(rows.all? { |row| row.is_a?(Hash) && row["table"].is_a?(String) })
      grouped = rows.group_by { |row| row.fetch("table") }
      TABLES.each do |table, kind|
        next if table == "moderator_groups" && engine == "smf20" && !tables.key?(table)
        subset = grouped.fetch(table, [])
        expected = tables[table]
        require_complete(expected.is_a?(Integer) && expected >= 0)
        require_complete(subset.all? { |row| row["type"] == kind && row["data"].is_a?(Hash) })
        require_complete(subset.size == expected) unless table == "members"
      end
      @groups = indexed(grouped, "membergroups", "id_group")
      @boards = indexed(grouped, "boards", "id_board")
      @profiles = indexed(grouped, "permission_profiles", "id_profile")
      @members = grouped.fetch("members", []).group_by { |row| positive(row.dig("data", "id_member")) }
      require_complete(@members.size == tables["members"] && !@members.key?(nil))
      @general = permissions(grouped, "permissions")
      @profile_permissions = permissions(grouped, "board_permissions")
      @moderators = assignments(grouped, "moderators", "id_member")
      @moderator_groups = assignments(grouped, "moderator_groups", "id_group")
      @settings = settings(grouped.fetch("settings", []))
      @ban_groups = indexed(grouped, "ban_groups", "id_ban_group")
      require_valid(@ban_groups.values.all? do |data|
        %w[cannot_access cannot_login cannot_post].all? { |key| !bit(data[key]).nil? }
      end)
      @bans = grouped.fetch("ban_items", [])
      require_valid(@bans.map { |row| positive(row.dig("data", "id_ban")) }.uniq.size == @bans.size &&
        @bans.all? { |row| positive(row.dig("data", "id_ban")) && @ban_groups.key?(positive(row.dig("data", "id_ban_group"))) &&
          integer(row.dig("data", "id_member"), min: 0) == row["member"] && [true, false].include?(row["active"]) })
    rescue Missing
      @failure = :incomplete_evidence
    rescue Invalid, KeyError, TypeError
      @failure = :invalid_evidence
    end

    def rights(member:, forum:)
      notes = []
      return result(nil, [@failure]) if @failure
      forum = positive(forum)
      board = @boards[forum]
      return result(nil, [:missing_forum]) unless board
      account = nil
      groups = [-1]
      if member
        member = positive(member)
        copies = @members[member]
        return result(nil, [:missing_member]) unless copies
        account, groups = member_groups(copies)
      end
      return result(nil, [:invalid_hierarchy]) unless valid_hierarchy?(board)
      notes << :independent_parent_acl if positive(board["id_parent"])
      profile = positive(board["id_profile"])
      return result(nil, notes + [:incomplete_evidence]) unless @profiles.key?(profile)
      policy = @profile_permissions.fetch(profile, {})
      if staff?(groups, member, forum, policy)
        return result(nil, notes + [:staff_scope])
      end
      if account && account.key?("is_activated")
        status = integer(account["is_activated"], min: 0, max: 255)
        return result(nil, notes + [:invalid_evidence]) unless status
        return result(false, notes + [:inactive_member]) unless [1, 11].include?(status)
      end
      visible = board_visibility(board, groups, notes)
      visible = tri_and(visible, flag("allow_guestAccess", notes)) unless member
      return result(false, notes) if visible == false

      redirected = bit(board["redirect_required"]) if board.key?("redirect_required")
      if redirected == true
        notes << :redirect_board
        rights = result(false, notes).merge(view: visible)
      else
        read = redirected == false ? visible : nil
        notes << :settings_unknown if redirected.nil?
        rights = { view: visible, read: read }
        rights.merge!(posting_rights(groups, policy, member, notes))
        %i[create_topic reply edit].each { |action| rights[action] = tri_and(read, rights[action]) }
        apply_warning(rights, account, notes) if account
      end
      apply_bans(rights, member, notes)
      if account && !account.key?("is_activated")
        notes << :activation_unknown
        uncertain!(rights, ACTIONS)
      end
      notes << :conditional_actions if %i[create_topic reply edit].any? { |action| rights[action] == true }
      rights.merge(notes: notes.uniq)
    rescue Invalid, KeyError, TypeError
      result(nil, notes + [:invalid_evidence])
    end

    private

    def result(value, notes) = ACTIONS.to_h { |action| [action, value] }.merge(notes: notes.uniq)
    def require_complete(value) = (raise Missing unless value)
    def require_valid(value) = (raise Invalid unless value)
    def modern? = @engine == "smf21"

    def integer(value, min: 0, max: 2**63 - 1)
      if value.is_a?(String)
        return unless /\A-?(?:0|[1-9]\d{0,18})\z/.match?(value)
        value = value.to_i
      end
      value if value.is_a?(Integer) && value.between?(min, max)
    end

    def positive(value) = integer(value, min: 1)
    def group_id(value) = integer(value, min: -1, max: 65_535)

    def bit(value)
      case integer(value, max: 1)
      when 0 then false
      when 1 then true
      end
    end

    def group_list(value, guest: true)
      require_valid(value.is_a?(String))
      return [] if value.empty?
      ids = value.split(",", -1).map { |token| group_id(token.strip) }
      require_valid(ids.none?(&:nil?) && (guest || !ids.include?(-1)))
      ids.uniq
    end

    def indexed(grouped, table, column)
      grouped.fetch(table, []).each_with_object({}) do |row, index|
        data = row.fetch("data")
        key = positive(data[column])
        require_valid(key && !index.key?(key))
        index[key] = data
      end
    end

    def permissions(grouped, table)
      global = table == "permissions"
      store = global ? {} : Hash.new { |hash, key| hash[key] = {} }
      grouped.fetch(table, []).each do |row|
        data = row.fetch("data")
        group, permission, add = group_id(data["id_group"]), data["permission"], bit(data["add_deny"])
        require_valid(group && permission.is_a?(String) && /\A[a-zA-Z0-9_]{1,30}\z/.match?(permission) && !add.nil?)
        profile = positive(data["id_profile"]) unless global
        require_valid(global || @profiles.key?(profile))
        entries = global ? store : store[profile]
        key = [group, permission]
        require_valid(!entries.key?(key))
        entries[key] = add
      end
      store
    end

    def assignments(grouped, table, kind)
      grouped.fetch(table, []).each_with_object(Hash.new { |hash, key| hash[key] = Set.new }) do |row, index|
        data = row.fetch("data")
        board, subject = positive(data["id_board"]), positive(data[kind])
        require_valid(board && subject && index[board].add?(subject))
      end
    end

    def settings(rows)
      allowed = modern? ? SETTINGS + SETTINGS_21 : SETTINGS
      rows.each_with_object({}) do |row, index|
        data = row.fetch("data")
        name = data["variable"]
        require_valid(row["type"] == "access_rule" && data.keys.sort == %w[value variable] &&
          allowed.include?(name) && !index.key?(name))
        index[name] = data["value"]
      end
    end

    def member_groups(copies)
      data = copies.first.fetch("data")
      primary = group_id(data["id_group"])
      post = group_id(data["id_post_group"])
      require_valid(primary && primary >= 0 && post && post >= 0)
      additional = group_list(data["additional_groups"], guest: false)
      expected = [[primary, true]] + additional.map { |id| [id, true] }
      expected << [post, false] if post.positive?
      actual = copies.map do |row|
        require_valid(row["member"] == positive(data["id_member"]) && row["data"] == data && [true, false].include?(row["active"]))
        [group_id(row["group"]), row["active"]]
      end
      require_valid(actual.none? { |id, _| id.nil? } && actual.tally == expected.tally)
      groups = ([primary, post] + additional).uniq
      require_valid(groups.all? { |id| id.zero? || @groups.key?(id) })
      [data, groups]
    end

    def valid_hierarchy?(board)
      seen = Set.new
      while board
        id = positive(board["id_board"])
        parent = integer(board["id_parent"], min: 0)
        return false unless id && parent && seen.add?(id)
        return true if parent.zero?
        board = @boards[parent]
      end
      false
    end

    def setting_flag(name)
      return nil unless @settings.key?(name)
      value = @settings[name]
      return false if value.nil? || value == ""
      bit(value)
    end

    def flag(name, notes)
      value = setting_flag(name)
      notes << :settings_unknown if value.nil?
      value
    end

    # Evaluate group grants first. Global and selected board-profile rows are
    # combined, then matching explicit denies remove grants only when enabled.
    def permission(groups, policy, name, notes)
      values = groups.flat_map { |group| [@general[[group, name]], policy[[group, name]]] }.compact
      return false unless values.include?(true)
      return true unless values.include?(false)
      denied = flag("permission_enable_deny", notes)
      denied.nil? ? nil : !denied
    end

    def staff?(groups, member, forum, policy)
      return true unless (groups & [1, 2, 3]).empty?
      return true if modern? && !(groups & Array(manager_groups([]))).empty?
      return true if member && (@moderators.fetch(forum, Set.new).include?(member) || !(groups & @moderator_groups.fetch(forum, Set.new).to_a).empty?)
      STAFF_PERMISSIONS.any? do |name|
        permission(groups, policy, name, []) != false
      end
    end

    def board_visibility(board, groups, notes)
      allowed = group_list(board["member_groups"])
      return !(allowed & groups).empty? unless modern?
      denied = group_list(board["deny_member_groups"])
      managers = manager_groups(notes)
      if managers
        allowed |= managers
        denied -= managers
      end
      can_see = !(groups & allowed).empty?
      can_see = nil if !can_see && managers.nil?
      return can_see if (groups & denied).empty?
      enabled = flag("deny_boards_access", notes)
      return can_see if enabled == false
      return false if enabled == true && managers
      can_see == false ? false : nil
    end

    def manager_groups(notes)
      unless @settings.key?("board_manager_groups")
        notes << :settings_unknown
        return nil
      end
      raw = @settings["board_manager_groups"]
      if raw.nil?
        [1] | @general.filter_map { |(group, name), allowed| group if name == "manage_boards" && allowed }
      else
        group_list(raw)
      end
    end

    def posting_rights(groups, policy, member, notes)
      perms = %w[post_new post_reply_any post_reply_own modify_own post_unapproved_topics post_unapproved_replies_any post_unapproved_replies_own].to_h do |name|
        [name, permission(groups, policy, name, notes)]
      end
      moderated = flag("postmod_active", notes) if perms.values_at("post_unapproved_topics", "post_unapproved_replies_any", "post_unapproved_replies_own").any? { |value| value != false }
      create = compare_submission(perms["post_new"], perms["post_unapproved_topics"], moderated, notes)
      reply = compare_submission(perms["post_reply_any"], perms["post_unapproved_replies_any"], moderated, notes)
      if member && reply == false
        own = compare_submission(perms["post_reply_own"], perms["post_unapproved_replies_own"], moderated, notes)
        if own != false
          notes << :own_topics_only
          reply = nil
        end
      end
      { create_topic: create, reply: reply, edit: member ? perms["modify_own"] : false }
    end

    def compare_submission(ordinary, pending, moderated, notes)
      return ordinary unless ordinary == false && pending != false && moderated != false
      notes << :approval_required if pending == true && moderated == true
      nil
    end

    def threshold(name, notes)
      unless @settings.key?(name)
        notes << :settings_unknown
        return nil
      end
      value = @settings[name]
      return 0 if value.nil? || value == ""
      number = integer(value, max: 100)
      notes << :settings_unknown if number.nil?
      number
    end

    def apply_warning(rights, account, notes)
      actions = %i[create_topic reply edit]
      return if actions.all? { |action| rights[action] == false }
      score = integer(account["warning"], max: 100)
      return if score == 0
      mute = threshold("warning_mute", notes)
      moderate = threshold("warning_moderate", notes)
      if score && mute && mute.positive? && score >= mute
        notes << :warning_restriction
        actions.each { |action| rights[action] = false }
      elsif score && moderate && moderate.positive? && score >= moderate
        notes << :warning_restriction
        moderated = flag("postmod_active", notes)
        if moderated == false
          %i[create_topic reply].each { |action| rights[action] = false }
        else
          notes << :approval_required if moderated
          uncertain!(rights, %i[create_topic reply])
        end
        uncertain!(rights, [:edit]) if mute.nil?
      else
        if mute.nil? || (score.nil? && mute != 0)
          notes << :warning_restriction
          uncertain!(rights, actions)
        elsif moderate.nil? || (score.nil? && moderate != 0)
          notes << :warning_restriction
          uncertain!(rights, %i[create_topic reply])
        end
      end
    end

    def apply_bans(rights, member, notes)
      @bans.each do |row|
        next unless row["active"]
        data = row["data"]
        group = @ban_groups.fetch(positive(data["id_ban_group"]))
        access, login, post = %w[cannot_access cannot_login cannot_post].map { |key| bit(group[key]) }
        require_valid([access, login, post].none?(&:nil?))
        direct = member && row["member"] == member
        unresolved = row["member"] == 0 || other_ban_selectors?(data)
        next unless direct || unresolved
        affected = if access || (member && login)
          ACTIONS
        elsif post
          %i[create_topic reply edit]
        else
          []
        end
        next if affected.empty?
        if direct
          notes << :direct_ban
          affected.each { |action| rights[action] = false }
        else
          notes << :unresolved_ban
          uncertain!(rights, affected)
        end
      end
    end

    def other_ban_selectors?(data)
      return true if %w[hostname email_address].any? { |key| !data[key].to_s.empty? }
      if modern?
        %w[ip_low ip_high].any? { |key| !data[key].to_s.empty? }
      else
        (1..4).any? { |index| ["ip_low#{index}", "ip_high#{index}"].any? { |key| data[key].to_i != 0 } }
      end
    end

    def uncertain!(rights, actions)
      actions.each { |action| rights[action] = nil if rights[action] == true }
    end

    def tri_and(a, b)
      return false if a == false || b == false
      return true if a == true && b == true
      nil
    end
  end
end
