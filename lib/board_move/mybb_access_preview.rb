require "set"
require_relative "access_record"

module BoardMove
  # Advisory reconstruction of stock MyBB forum capabilities from one
  # stopped source snapshot. It never authenticates a member or grants access.
  class MybbAccessPreview
    RIGHTS = %i[view read create_topic reply edit].freeze
    TABLES = %w[usergroups users forums forumpermissions moderators banned banfilters settings].freeze
    FLAGS = %w[canview canviewthreads canpostthreads canpostreplys caneditposts].freeze
    OWN_FLAGS = %w[canonlyviewownthreads canonlyreplyownthreads].freeze
    STAFF_FLAGS = %w[cancp canmodcp issupermod].freeze
    SETTINGS = %w[boardclosed forcelogin emailkeep].freeze

    def initialize(engine:, rows:, tables:)
      raise Invalid, "Unsupported MyBB permission preview profile" unless engine == "mybb18"
      raise Invalid, "Invalid access preview evidence" unless rows.is_a?(Array) && tables.is_a?(Hash)
      @tables = tables
      @records = Hash.new { |hash, key| hash[key] = [] }
      @invalid = Set.new
      rows.each do |row|
        next unless row.is_a?(Hash) && TABLES.include?(row["table"])
        table = row.fetch("table")
        expected = case table
        when "usergroups" then "access_group"
        when "users" then "access_member"
        when "banned", "banfilters" then "access_ban"
        else "access_rule"
        end
        begin
          AccessRecord.validate!(row)
          raise Invalid, "Mismatched access evidence" unless row["type"] == expected
          @records[table] << row
        rescue Invalid, KeyError, TypeError
          @invalid.add(table)
        end
      end
      @groups = index("usergroups") { |row| matching_id(row, "id", "gid") }
      @forums = index("forums") { |row| matching_id(row, "forum", "fid") }
      @permissions = index("forumpermissions") do |row|
        forum, group = matching_id(row, "forum", "fid"), matching_id(row, "group", "gid")
        [forum, group] if forum && group
      end
      @memberships = @records["users"].group_by { |row| matching_id(row, "member", "uid") }
      @invalid.add("users") if @memberships.key?(nil)
      @bans = @records["banned"].group_by { |row| matching_id(row, "member", "uid") }
      @invalid.add("banned") if @bans.key?(nil)
      @settings = index("settings") { |row| row.dig("data", "name") if SETTINGS.include?(row.dig("data", "name")) }
      @moderators = @records["moderators"].group_by { |row| matching_id(row, "forum", "fid") }
      @invalid.add("moderators") if @moderators.key?(nil)
    end

    # view is permission to open a local forum page. read/reply refer to
    # ordinary published threads, edit to one's own ordinary published post.
    # Thread-by-thread limits are explicitly marked as conditional.
    def rights(member:, forum:)
      notes = Set.new
      unless positive?(forum) && (member.nil? || positive?(member))
        notes.add(:invalid_evidence)
        return result(nil, notes)
      end
      chain = forum_chain(forum, notes)
      return result(nil, notes) unless chain
      active = conjunction(chain.map { |data| bit(data, "active", notes) })
      if active == false
        notes.add(:forum_inactive)
        return result(false, notes)
      end
      member_data, group_ids = memberships(member, notes)
      return result(nil, notes) unless group_ids
      groups = group_data(group_ids, notes)
      return result(nil, notes) unless groups
      # An active or expired native ban may substitute original membership
      # when the account next authenticates. Do not infer this from its ID.
      if member
        banned = banned?(member, groups, notes)
        notes.add(:ban) if banned == true
        return result(nil, notes) unless banned == false
      end
      global_view = combined(groups, "canview", notes)
      return result(false, notes) if global_view == false
      global = conjunction([global_view, active, board_access(member, groups, notes), password_access(chain, notes), filter_access(member, notes)])
      return result(false, notes) if global == false

      data = chain.last
      type = data["type"]
      if !%w[f c].include?(type)
        notes.add(type.nil? ? :missing_evidence : :invalid_evidence)
        type = nil
      end
      redirect = bit(data, "is_redirect", notes)
      if redirect == true
        notes.add(:redirect)
        return result(false, notes)
      end
      global = conjunction([global, negate(redirect)])
      levels = effective_groups(group_ids, groups, chain, notes)
      return result(nil, notes) unless levels
      local = FLAGS.to_h { |flag| [flag, combined(levels.map(&:first), flag, notes)] }
      view = conjunction([global, local["canview"]])
      if type == "c"
        notes.add(:forum_category)
        return { view: view, read: false, create_topic: false, reply: false, edit: false, notes: notes.to_a }
      end
      normal_forum = type == "f" ? true : nil
      open = bit(data, "open", notes)
      notes.add(:forum_closed) if open == false
      own_view = restricted?(levels, "canview", OWN_FLAGS[0], notes)
      own_reply = restricted?(levels, "canpostreplys", OWN_FLAGS[1], notes)
      if own_view == true || own_reply == true
        notes.add(:own_threads)
      end
      suspended = if member
        bit(member_data, "suspendposting", notes)
      else
        false
      end
      notes.add(:posting_suspended) if suspended == true
      posting = conjunction([normal_forum, open, negate(suspended)])
      staff = staff_status(member, groups, group_ids, chain, notes)
      notes.add(:staff) if staff == true

      read = conjunction([view, normal_forum, local["canviewthreads"], unrestricted(own_view)])
      create = conjunction([view, posting, local["canpostthreads"]])
      reply = conjunction([read, posting, local["canpostreplys"], unrestricted(own_reply)])
      # MyBB's own-post edit endpoint checks the edit flag, authorship,
      # forum/thread state and global access independently of canviewthreads.
      edit = conjunction([global, normal_forum, open, negate(suspended), local["caneditposts"]])
      if staff != false && suspended != true && global != false && normal_forum != false
        edit = nil # moderators have contextual overrides and extra powers
      elsif member.nil? && edit == true
        notes.add(:guest_edit_unverified)
        edit = nil
      end
      if create != false || reply != false
        post_limit = group_limit(groups, "maxposts", %w[canpostthreads canpostreplys], notes)
        if post_limit.nil? || post_limit.positive?
          notes.add(:posting_limit) if post_limit&.positive?
          create = conditional(create)
          reply = conditional(reply)
        end
        moderated = combined(levels.map(&:first), "modthreads", notes, optional: true)
        moderated_reply = combined(levels.map(&:first), "modposts", notes, optional: true)
        personal = member && bit(member_data, "moderateposts", notes, optional: true)
        notes.add(:moderated_posting) if moderated == true || moderated_reply == true || personal == true
      end
      if edit == true
        time_limit = group_limit(groups, "edittimelimit", ["caneditposts"], notes)
        if time_limit.nil? || time_limit.positive?
          notes.add(:edit_time_limit) if time_limit&.positive?
          edit = nil
        end
      end
      if edit != false && combined(levels.map(&:first), "mod_edit_posts", notes, optional: true) == true
        notes.add(:moderated_posting)
      end
      notes.add(:consent_status) if member && bit(member_data, "coppauser", notes, optional: true) == true
      { view: view, read: read, create_topic: create, reply: reply, edit: edit, notes: notes.to_a }
    end

    private

    def result(value, notes) = RIGHTS.to_h { |key| [key, value] }.merge(notes: notes.to_a)
    def number(value)
      return value if value.is_a?(Integer) && value.between?(0, 2**63 - 1)
      return value.to_i if value.is_a?(String) && value.match?(/\A(?:0|[1-9][0-9]{0,18})\z/) && value.to_i <= 2**63 - 1
    end
    def positive?(value) = value.is_a?(Integer) && value.between?(1, 2**63 - 1)
    def negate(value) = value.nil? ? nil : !value
    def conditional(value) = value == false ? false : nil
    def unrestricted(value) = value == false ? true : nil

    def conjunction(values)
      return false if values.include?(false)
      values.all? { |value| value == true } ? true : nil
    end

    def bit(data, field, notes, optional: false)
      value = number(data[field])
      return value == 1 if [0, 1].include?(value)
      notes.add(data.key?(field) ? :invalid_evidence : :missing_evidence) unless optional && !data.key?(field)
      nil
    end

    def combined(groups, field, notes, optional: false)
      values = groups.map { |data| bit(data, field, notes, optional: optional) }
      return nil if values.include?(nil)
      values.include?(true)
    end

    def matching_id(row, top, raw)
      value = row[top]
      value if positive?(value) && value == number(row.dig("data", raw))
    end

    def index(table)
      @records[table].group_by { |row| yield(row) }.tap do |entries|
        @invalid.add(table) if entries.key?(nil)
      end
    end

    def complete?(table, notes)
      if @invalid.include?(table)
        notes.add(:invalid_evidence)
        return false
      end
      known = number(@tables[table])
      count = table == "users" ? @memberships.size : @records[table].size
      if known.nil? || (table == "settings" ? known < count : known > count)
        notes.add(:missing_evidence)
        return false
      end
      unless table == "settings" || known == count
        notes.add(:invalid_evidence)
        return false
      end
      true
    end

    def fetch_unique(index, key, notes)
      entries = index[key]
      unless entries&.one?
        notes.add(entries ? :invalid_evidence : :missing_evidence)
        return
      end
      entries.first.fetch("data")
    end

    def id_list(value)
      return [] if value == ""
      return unless value.is_a?(String)
      parts = value.split(",", -1).map { |token| number(token) }
      parts if parts.all? { |id| positive?(id) }
    end

    def memberships(member, notes)
      return [{}, [1]] if member.nil? # stock session guest group
      return unless complete?("users", notes)
      rows = @memberships[member]
      unless rows&.any?
        notes.add(:missing_evidence)
        return
      end
      data = rows.first.fetch("data")
      primary = number(data["usergroup"])
      additional = id_list(data["additionalgroups"])
      unless positive?(primary) && additional && rows.all? { |row| row["active"] == true && row["data"] == data }
        notes.add(:invalid_evidence)
        return
      end
      ids = [primary, *additional].uniq
      unless ids.sort == rows.map { |row| row["group"] }.uniq.sort
        notes.add(:missing_evidence)
        return
      end
      [data, ids]
    end

    def group_data(ids, notes)
      return unless complete?("usergroups", notes)
      groups = ids.map { |id| fetch_unique(@groups, id, notes) }
      groups unless groups.include?(nil)
    end

    def forum_chain(forum, notes)
      return unless complete?("forums", notes)
      chain, seen = [], Set.new
      id = forum
      while id.positive?
        unless seen.add?(id)
          notes.add(:invalid_evidence)
          return
        end
        data = fetch_unique(@forums, id, notes)
        return unless data
        chain.unshift(data)
        id = number(data["pid"])
        unless id
          notes.add(:invalid_evidence)
          return
        end
      end
      ancestors = []
      chain.each do |data|
        ancestors << number(data["fid"])
        if !data.key?("parentlist")
          notes.add(:missing_evidence)
          return
        elsif id_list(data["parentlist"]) != ancestors
          notes.add(:invalid_evidence)
          return
        end
      end
      chain
    end

    # MyBB caches the nearest complete rule per group, then combines groups.
    # A group's missing rule inherits its parent rule, or its group defaults
    # when no ancestor defines a rule for that group.
    def effective_groups(ids, groups, chain, notes)
      return unless complete?("forumpermissions", notes)
      result = ids.zip(groups).map do |group, defaults|
        key = chain.reverse_each.lazy.map { |data| [number(data["fid"]), group] }.find { |pair| @permissions.key?(pair) }
        key ? [fetch_unique(@permissions, key, notes), true] : [defaults, false]
      end
      result unless result.any? { |data, _| data.nil? }
    end

    # Own-thread restrictions are special in fetch_forum_permissions. A
    # granting group with no ownership restriction clears the restriction.
    # The stock global usergroups table lacks these two ownership columns.
    def restricted?(levels, grant_field, own_field, notes)
      restrictions = levels.map do |data, custom|
        own = custom ? bit(data, own_field, notes) : false
        grant = bit(data, grant_field, notes)
        return false if grant == true && own == false
        own
      end
      restrictions.include?(nil) ? nil : restrictions.include?(true)
    end

    def setting(key, notes)
      return unless complete?("settings", notes)
      data = fetch_unique(@settings, key, notes)
      bit(data, "value", notes) if data
    end

    def board_access(member, groups, notes)
      closed = setting("boardclosed", notes)
      bypass = combined(groups, "canviewboardclosed", notes)
      closed_gate = if closed == false || bypass == true
        true
      elsif closed == true && bypass == false
        notes.add(:board_closed)
        false
      end
      force = member ? false : setting("forcelogin", notes)
      notes.add(:force_login) if force == true
      conjunction([closed_gate, negate(force)])
    end

    def password_access(chain, notes)
      values = chain.map { |data| bit(data, "password_required", notes) }
      notes.add(:forum_password) if values.include?(true)
      values.all? { |value| value == false } ? true : nil
    end

    def filter_access(member, notes)
      return unless complete?("banfilters", notes)
      types = @records["banfilters"].map { |row| number(row.dig("data", "type")) }
      unless types.all? { |type| [1, 2, 3].include?(type) }
        notes.add(:invalid_evidence)
        return
      end
      notes.add(:ip_filter) if types.include?(1)
      email = member && types.include?(3) && setting("emailkeep", notes) != true
      notes.add(:email_filter) if email
      true unless types.include?(1) || email
    end

    def banned?(member, groups, notes)
      return unless complete?("banned", notes)
      return true if @bans.key?(member)
      flags = groups.map { |data| bit(data, "isbannedgroup", notes) }
      return true if flags.include?(true)
      flags.include?(nil) ? nil : false
    end

    def staff_status(member, groups, ids, chain, notes)
      return false if member.nil?
      flags = STAFF_FLAGS.map { |flag| combined(groups, flag, notes) }
      return true if flags.include?(true)
      return nil unless complete?("moderators", notes)
      assignments = chain.flat_map { |data| @moderators.fetch(number(data["fid"]), []) }
      assignments.each do |row|
        data = row.fetch("data")
        target = number(data["id"])
        group = bit(data, "isgroup", notes)
        unless positive?(target) && !group.nil?
          notes.add(:invalid_evidence)
          return nil
        end
        return true if group ? ids.include?(target) : target == member
      end
      flags.include?(nil) ? nil : false
    end

    # MyBB's group limit uses zero as unlimited, and enabled groups take
    # precedence for a limit controlled by their corresponding switches.
    def group_limit(groups, field, switches, notes)
      selected = groups
      if groups.length > 1
        flags = groups.map { |data| switches.map { |flag| bit(data, flag, notes) } }
        return if flags.flatten.include?(nil)
        selected = groups.zip(flags).filter_map { |data, bits| data if bits.include?(true) }
        selected = groups.first(1) if selected.empty?
      end
      values = selected.map do |data|
        value = number(data[field])
        notes.add(data.key?(field) ? :invalid_evidence : :missing_evidence) if value.nil?
        value
      end
      return if values.include?(nil)
      values.include?(0) ? 0 : values.max
    end
  end
end
