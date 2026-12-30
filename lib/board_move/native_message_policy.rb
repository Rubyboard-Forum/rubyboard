module BoardMove
  # Ordinary incoming PMs only. Site flags and a member's own choice can
  # narrow access. Neither this preference nor a buddy list grants access.
  # Group permissions and individual blocks travel separately.
  class NativeMessagePolicy
    UNKNOWN = "Incoming messages disabled because a native setting is missing or invalid"
    RESTRICTED = "Restricted native inbox kept closed to ordinary messages"
    SITE = "Incoming messages disabled by site policy"
    BLOCKS = "Incoming messages disabled because the site cannot enforce individual blocks"
    UNAVAILABLE = "Cannot set incoming messages on this destination account"

    def initialize(db, engine)
      @db = db
      case engine
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        @table, @key, @flag, @guard = %w[users user_id user_allow_pm user_type]
        @disabled, @off = 1, 0
        @settings, @name, @value = %w[config config_name config_value]
        @required = %w[allow_privmsg]
      when "mybb18"
        @table, @key, @flag, @guard = %w[users uid receivepms usergroup]
        @disabled, @off = 7, 0
        @settings, @name, @value = %w[settings name value]
        @required = %w[enablepms allowbuddyonly]
      when "smf20", "smf21"
        @table, @key, @flag, @guard = %w[members id_member pm_receive_from is_activated]
        @disabled, @off = 10, 3
        @settings, @name, @value = %w[settings variable value]
        @required = %w[enable_buddylist]
      else
        raise BoardTransfer::Invalid, "Unknown private message profile"
      end
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      members.each_slice(250) do |ids|
        ids.each { |member| validate_member!(member) }
        rows = {}
        if available?
          @db.query(<<~SQL).rows.each do |member, flag, other|
            SELECT #{@key},#{digit(@flag)},#{extra} FROM {prefix}#{@table}
            WHERE #{@key} IN (#{ids.join(",")})
          SQL
            rows[member] = [flag, other]
          end
        end
        ids.each do |member|
          allowed, reason = classify(*rows.fetch(member, [nil, nil]))
          issue.call("message_policy", member, reason) if reason
          yield member, allowed
        end
      end
    end

    # NativeAccounts supplies a new, disabled destination ID. The caller
    # writes block lists first and owns the transaction. Only alter the
    # receipt switch, never the buddy list, activation or notifications.
    def write(member:, allowed:, issue:)
      validate_member!(member)
      unless allowed == true || allowed == false
        raise BoardTransfer::Invalid, "Expected an incoming message preference"
      end
      unless available? && columns(@table).include?(@guard)
        return issue.call("message_policy", member, UNAVAILABLE)
      end
      @transactional ||= @db.require_transactional!([@table])
      filter = "#{@key}=#{member} AND #{@guard}=#{@disabled}"
      row = @db.query("SELECT #{extra} FROM {prefix}#{@table} WHERE #{filter} FOR UPDATE").rows.first
      return issue.call("message_policy", member, UNAVAILABLE) unless row

      # On SMF 1 is "except ignored", while 0 would bypass every block.
      if allowed
        allowed, reason = classify("1", row.first)
        issue.call("message_policy", member, reason) if reason
      end
      @db.query("UPDATE {prefix}#{@table} SET #{@flag}=#{allowed ? 1 : @off} WHERE #{filter}")
    end

    private

    def validate_member!(member)
      return if member.is_a?(Integer) && member.between?(@key == "user_id" ? 2 : 1, 2**32 - 1)
      raise BoardTransfer::Invalid, "Invalid native inbox account"
    end

    def columns(table)
      @columns ||= {}
      @columns[table] ||= @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
    end

    def available?
      ([@key, @flag] - columns(@table)).empty?
    end

    def digit(field)
      "CASE WHEN OCTET_LENGTH(#{field})=1 THEN CAST(#{field} AS CHAR) END"
    end

    def extra
      case @flag
      when "receivepms"
        columns(@table).include?("receivefrombuddy") ? digit("receivefrombuddy") : "NULL"
      when "pm_receive_from"
        columns(@table).include?("pm_ignore_list") ? "IF(COALESCE(OCTET_LENGTH(pm_ignore_list),0)>0,1,0)" : "NULL"
      else
        "NULL"
      end
    end

    def settings = @site ||= read_settings

    def read_settings
      return {} unless ([@name, @value] - columns(@settings)).empty?
      names = @required.map { |name| "'#{name}'" }.join(",")
      rows = @db.query(<<~SQL).rows
        SELECT #{@name},#{digit(@value)} FROM {prefix}#{@settings}
        WHERE #{@name} IN (#{names}) LIMIT #{@required.size + 1}
      SQL
      return {} unless rows.map(&:first).sort == @required.sort && rows.all? { |_, value| %w[0 1].include?(value) }
      rows.to_h
    end

    def classify(flag, other)
      return [false, UNKNOWN] if settings.empty?
      case @flag
      when "user_allow_pm"
        return [false, UNKNOWN] unless %w[0 1].include?(flag)
        return [false, SITE] if flag == "1" && settings["allow_privmsg"] == "0"
      when "receivepms"
        return [false, UNKNOWN] unless %w[0 1].include?(flag) && %w[0 1].include?(other)
        return [false, SITE] if flag == "1" && settings["enablepms"] == "0"
        # Preserve buddy-only intent even if allowbuddyonly is currently
        # disabled or no accepted buddies survived the move.
        return [false, RESTRICTED] if other == "1"
      when "pm_receive_from"
        return [false, UNKNOWN] unless %w[0 1 2 3].include?(flag) && [0, 1].include?(other)
        return [false, RESTRICTED] if %w[2 3].include?(flag)
        return [false, BLOCKS] if other == 1 && settings["enable_buddylist"] == "0"
        return [true, nil]
      end
      [flag == "1", nil]
    end
  end
end
