require "cgi"
require_relative "access_record"

module BoardMove
  class NativeAccessSource
    def initialize(db, engine)
      @db, @engine = db, engine
      @columns = {}
    end

    def write(package)
      @package = package
      if @engine.start_with?("phpbb")
        phpbb
      elsif @engine.start_with?("smf")
        smf
      else
        mybb
      end
    end

    private

    def phpbb
      groups("groups", "group_id", "group_name")
      rows("user_group") do |data|
        membership("user_group", data, data["user_id"], data["group_id"], [0, "0"].include?(data["user_pending"]))
      end
      %w[acl_options acl_roles acl_roles_data acl_users acl_groups].each { |table| rules(table) }
      rules("users", fields: %w[user_id user_type])
      rules("forums", fields: %w[forum_id parent_id forum_status forum_type forum_password_required])
      rows("banlist") do |data|
        ban("banlist", data, data["ban_userid"], data["ban_start"], data["ban_end"], data["ban_exclude"].to_i.zero?)
      end
    end

    def smf
      groups("membergroups", "id_group", "group_name")
      rows("members", fields: %w[id_member id_group additional_groups id_post_group is_activated warning]) do |data|
        member = data["id_member"]
        membership("members", data, member, data["id_group"], true)
        parse_groups(data["additional_groups"]).each { |group| membership("members", data, member, group, true) }
        membership("members", data, member, data["id_post_group"], false) if data["id_post_group"].to_i.positive?
      end
      %w[permissions permission_profiles board_permissions moderators moderator_groups].each { |table| rules(table) }
      rules("boards", fields: %w[id_board id_parent member_groups deny_member_groups id_profile redirect_required])
      settings = %w[allow_guestAccess permission_enable_deny postmod_active warning_mute warning_moderate]
      settings += %w[deny_boards_access board_manager_groups] if @engine == "smf21"
      access_settings("variable", settings)
      restrictions = {}
      rows("ban_groups") do |data|
        restrictions[data.fetch("id_ban_group")] = data
        ban("ban_groups", data, nil, data["ban_time"], data["expire_time"], false)
      end
      rows("ban_items") do |data|
        group = restrictions[data["id_ban_group"]] || {}
        blocks = %w[cannot_access cannot_login cannot_post].any? { |key| group[key].to_i == 1 }
        # SMF uses SQL NULL for permanent. A stored numeric zero is
        # expired, even though the portable format uses zero for permanent.
        expiry = group["expire_time"]
        current = group.key?("expire_time") && (expiry.nil? || expiry.to_i.positive?)
        ban("ban_items", data, data["id_member"], group["ban_time"], expiry, blocks && current)
      end
    end

    def mybb
      groups("usergroups", "gid", "title")
      rows("users", fields: %w[uid usergroup additionalgroups displaygroup suspendposting suspensiontime moderateposts moderationtime coppauser]) do |data|
        member = data["uid"]
        membership("users", data, member, data["usergroup"], true)
        parse_groups(data["additionalgroups"]).each { |group| membership("users", data, member, group, true) }
      end
      %w[forumpermissions moderators].each { |table| rules(table) }
      rules("forums", fields: %w[fid pid active open type parentlist password_required is_redirect])
      access_settings("name", %w[boardclosed forcelogin emailkeep])
      rows("banned") do |data|
        ban("banned", data, data["uid"], data["dateline"], data["lifted"], true)
      end
      rows("banfilters") { |data| ban("banfilters", data, nil, data["dateline"], 0, false) }
    end

    def groups(table, key, label)
      rows(table) do |data|
        next unless data[key].to_i.positive?
        @package.add("access_group", table: table, id: data[key].to_i, name: CGI.unescapeHTML(data[label].to_s), data: data)
      end
    end

    def membership(table, data, member, group, active)
      return unless member.to_i.positive? && !group.nil? && group.to_i >= 0
      @package.add("access_member", table: table, member: member.to_i, group: group.to_i, active: active, data: data)
    end

    def rules(table, fields: nil)
      rows(table, fields: fields) do |data|
        forum = data["forum_id"] || data["id_board"] || data["fid"] || 0
        group = data["group_id"] || data["id_group"] || data["gid"] || 0
        member = data["user_id"] || data["id_member"] || data["uid"] || 0
        @package.add("access_rule", table: table, forum: forum.to_i, group: [group.to_i, 0].max, member: member.to_i, data: data)
      end
    end

    def ban(table, data, member, starts, ends, enforce)
      starts, ends = starts.to_i, ends.to_i
      active = enforce && starts <= Time.now.to_i && (ends.zero? || ends > Time.now.to_i)
      @package.add("access_ban", table: table, member: member.to_i, starts: starts, ends: ends, active: active, data: data)
    end

    def parse_groups(value)
      value.to_s.split(",").map(&:strip).grep(/\A[0-9]+\z/).map(&:to_i).uniq
    end

    # Never select the actual forum password, hash or redirect destination.
    PRESENCE = {
      "forum_password_required" => "forum_password", "password_required" => "password",
      "redirect_required" => "redirect", "is_redirect" => "linkto"
    }.freeze

    def columns_for(table)
      @columns[table] ||= @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' ORDER BY ordinal_position").rows.map(&:first)
    end

    # Query only the stock switches needed to interpret permission evidence.
    # An absent setting is distinct from an older transfer with no evidence.
    def access_settings(key, names)
      return unless @db && ([key, "value"] - columns_for("settings")).empty?
      values = @db.query(<<~SQL).rows
        SELECT `#{key}`, `value` FROM {prefix}settings
        WHERE BINARY `#{key}` IN (#{names.map { |name| "'#{name}'" }.join(",")})
        ORDER BY `#{key}`
      SQL
      values = values.group_by(&:first)
      names.each do |name|
        pairs = values.fetch(name, [])
        next if pairs.length > 1
        value = pairs.dig(0, 1)
        unless value.nil?
          value = value.to_s
          valid = name == "board_manager_groups" ? /\A[-0-9, ]{0,4096}\z/ : /\A[0-9]{1,10}\z/
          next unless valid.match?(value)
        end
        @package.add("access_rule", table: "settings", member: 0, group: 0, forum: 0, data: { key => name, "value" => value })
      end
    end

    def rows(table, fields: nil)
      columns = columns_for(table)
      derived = fields ? PRESENCE.slice(*fields).select { |_, original| columns.include?(original) } : {}
      selected = fields ? (fields - PRESENCE.keys) & columns : columns
      return if selected.empty?
      raise Invalid, "Invalid access schema" unless selected.all? { |name| /\A[a-zA-Z0-9_]+\z/.match?(name) }
      expressions = selected.map { |name| "`#{name}`" }
      derived.each_value { |column| expressions << "(OCTET_LENGTH(`#{column}`) > 0)" }
      selected += derived.keys
      names = expressions.join(",")
      offset = 0
      loop do
        page = @db.query("SELECT #{names} FROM {prefix}#{table} ORDER BY #{names} LIMIT 250 OFFSET #{offset}").rows
        page.each do |values|
          data = selected.zip(values).to_h do |name, value|
            if value.is_a?(String)
              utf8 = value.dup.force_encoding(Encoding::UTF_8)
              value = utf8.valid_encoding? && !%w[ip_low ip_high].include?(name) ? utf8 : "hex:#{value.unpack1('H*')}"
            end
            [name, value]
          end
          yield data
        end
        break if page.size < 250
        offset += page.size
      end
    end
  end
end
