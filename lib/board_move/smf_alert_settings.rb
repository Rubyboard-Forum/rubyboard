require "set"

module BoardMove
  # SMF 2.0 stores email preferences on members plus a theme option. SMF
  # 2.1 has bitmasked in-app/email transports and real defaults at member 0.
  # Treat these as preferences, never access grants, subscriptions or delivery.
  class SmfAlertSettings
    LEGACY_COLUMNS = %w[notify_announcements notify_regularity notify_send_body notify_types pm_email_notify].freeze
    LEGACY_RULES = {
      "notify_announcements" => 0..1, "notify_regularity" => 0..3, "notify_send_body" => 0..1,
      "notify_types" => 1..4, "pm_email_notify" => 0..2, "auto_notify" => 0..1
    }.freeze
    MASKS = %w[topic_notify board_notify msg_mention msg_quote unapproved_reply groupr_approved groupr_rejected
      unapproved_attachment unapproved_post msg_report msg_report_reply member_report member_report_reply member_register
      member_group_request request_group warn_any birthday event_new paidsubs_expiring].freeze
    ALERT_ONLY = %w[msg_like buddy_request].freeze
    PM_MASKS = %w[pm_new pm_reply].freeze
    MODERN_RULES = (MASKS + PM_MASKS).to_h { |key| [key, 0..3] }.merge(
      ALERT_ONLY.to_h { |key| [key, 0..1] },
      "alert_timeout" => 0..127, "announcements" => 0..1, "msg_auto_notify" => 0..1,
      "msg_receive_body" => 0..1, "msg_notify_pref" => 0..4, "msg_notify_type" => 1..4, "pm_notify" => 1..2
    ).freeze
    PREF_COLUMNS = %w[id_member alert_pref alert_value].freeze
    THEME_COLUMNS = %w[id_member id_theme variable value].freeze
    MAPPED = { "reply" => "topic_notify", "new_topic" => "board_notify", "mention" => "msg_mention" }.freeze
    LEGACY_SILENT = { "notify_announcements" => 0, "notify_regularity" => 1, "notify_send_body" => 0,
      "notify_types" => 4, "pm_email_notify" => 0 }.freeze

    def self.valid_rules?(engine, rules)
      schema = case engine
      when "smf20" then LEGACY_RULES
      when "smf21" then MODERN_RULES
      end
      schema && rules.is_a?(Hash) && rules.all? do |key, value|
        key.is_a?(String) && value.is_a?(Integer) && schema[key]&.include?(value)
      end || false
    end

    def initialize(db, engine, tag: nil)
      raise Invalid, "Unknown SMF alert profile" unless %w[smf20 smf21].include?(engine)
      unless tag.nil? || (tag.is_a?(String) && tag.ascii_only? && /\A[a-f0-9]{12}\z/.match?(tag))
        raise Invalid, "Invalid SMF destination import tag"
      end
      @db, @engine, @tag = db, engine, tag
      @columns = {}
      @written = Set.new
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      ids = members.to_a
      unless ids.size <= 250 && ids.uniq.size == ids.size && ids.all? { |id| id?(id) }
        raise Invalid, "Invalid SMF alert member batch"
      end
      return if ids.empty?
      unless columns("members").key?("id_member")
        ids.each { |id| issue.call("alerts", id, "SMF member settings unavailable") }
        return
      end
      ids.sort!
      if legacy?
        read_legacy(ids, issue) { |id, fields| yield id, fields }
      else
        read_modern(ids, issue) { |id, fields| yield id, fields }
      end
    end

    def write(member:, fields:, issue:)
      raise Invalid, "Invalid SMF destination member" unless id?(member)
      unless valid_fields?(fields)
        issue.call("alerts", member, "Unknown or malformed native alert preferences")
        return false
      end
      unless @tag && !@written.include?(member)
        issue.call("alerts", member, "Fresh disabled SMF member could not be verified")
        return false
      end
      # Native per-content preferences are deliberately absent from the
      # rule schema. Source board/topic numbers never become destination IDs.
      rules = fields["engine"] == @engine ? fields.fetch("rules") : {}
      written = if legacy?
        write_legacy(member, fields, rules, issue)
      else
        write_modern(member, fields, rules, issue)
      end
      @written.add(member) if written
      written
    end

    private

    def legacy? = @engine == "smf20"
    def id?(value) = value.is_a?(Integer) && value.between?(1, 2**63 - 1)

    def valid_fields?(fields)
      return false unless fields.is_a?(Hash) && (fields.keys - ["engine", "rules", *MAPPED.keys]).empty? &&
        MAPPED.keys.all? { |key| !fields.key?(key) || [true, false].include?(fields[key]) }
      if fields["engine"] == @engine
        self.class.valid_rules?(@engine, fields["rules"])
      else
        (ENGINES + ["rubyboard"]).include?(fields["engine"]) && fields["rules"] == {}
      end
    end

    def columns(table)
      @columns[table] ||= if @db.table_names.include?(table)
        @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.filter_map do |name, type, _, _, default, _|
          text = %w[email_address alert_pref variable value].include?(name)
          accepted = text ? /\A(?:char|varchar|text|tinytext|mediumtext|longtext)(?:\(|\b)/ : /\A(?:tinyint|smallint|mediumint|int|bigint)(?:\(|\b)/
          [name, default] if accepted.match?(type)
        end.to_h
      else
        {}
      end
    end

    def fresh?(member)
      fields = %w[is_activated email_address] + (columns("members").key?("last_login") ? ["last_login"] : [])
      rows = @db.query("SELECT #{fields.join(',')} FROM {prefix}members WHERE id_member=#{member} FOR UPDATE").rows
      return false unless rows.one?
      activated, email, login = rows.first
      return false unless activated == 10 && email.is_a?(String) && email.ascii_only? &&
        (fields.size == 2 || login == 0)
      match = /\Arb-#{@tag}-([1-9][0-9]{0,18})@example\.invalid\z/.match(email)
      match && id?(Integer(match[1]))
    end

    def has_columns?(table, names) = (names - columns(table).keys).empty?

    def read_legacy(ids, issue)
      fields = LEGACY_COLUMNS & columns("members").keys
      member_rows = @db.query("SELECT id_member#{fields.map { |key| ",#{key}" }.join} FROM {prefix}members WHERE id_member IN (#{ids.join(',')})").rows.group_by(&:first)
      themes = legacy_themes(ids)
      ids.each do |id|
        matches = member_rows[id]
        unless matches&.one?
          issue.call("alerts", id, "Missing or ambiguous SMF member settings")
          next
        end
        issue.call("alerts", id, "Some legacy SMF notification columns are unavailable") if fields.size != LEGACY_COLUMNS.size
        rules = {}
        fields.zip(matches.first.drop(1)).each do |key, value|
          if self.class.valid_rules?(@engine, { key => value })
            rules[key] = value
          else
            issue.call("alerts", id, "Malformed SMF notification setting omitted")
          end
        end
        if themes
          # Profile saves write id_theme=1. A theme-specific override may
          # alter behavior by page, so do not guess a global preference.
          theme_rows = themes[id] || themes[-1] || []
          main = theme_rows.select { |theme, _| theme == 1 }
          if main.one? && theme_rows.map(&:first).uniq.size == theme_rows.size && %w[0 1].include?(main.first.last) &&
              theme_rows.all? { |_, value| value == main.first.last }
            rules["auto_notify"] = Integer(main.first.last)
          elsif theme_rows.any?
            issue.call("alerts", id, "Ambiguous theme-specific SMF automatic notification setting omitted")
          end
        end
        yield id, { "engine" => @engine, "rules" => rules } unless rules.empty?
      end
    end

    def legacy_themes(ids)
      return unless has_columns?("themes", THEME_COLUMNS)
      rows = @db.query(<<~SQL).rows
        SELECT id_member,id_theme,value FROM {prefix}themes
        WHERE id_member IN (-1,#{ids.join(',')}) AND BINARY variable='auto_notify'
        ORDER BY id_member,id_theme
      SQL
      rows.group_by(&:first).transform_values { |values| values.map { |row| row.drop(1) } }
    end

    def read_modern(ids, issue)
      unless has_columns?("user_alerts_prefs", PREF_COLUMNS)
        ids.each { |id| issue.call("alerts", id, "SMF alert preferences table unavailable") }
        return
      end
      found = @db.query("SELECT id_member FROM {prefix}members WHERE id_member IN (#{ids.join(',')})").rows.flatten.tally
      rules, invalid, unknown = modern_rows([0, *ids])
      ids.each do |id|
        unless found[id] == 1
          issue.call("alerts", id, "Missing or ambiguous SMF member settings")
          next
        end
        malformed = (invalid.fetch(0, []) - rules.fetch(id, {}).keys) | invalid.fetch(id, [])
        effective = rules.fetch(0, {}).merge(rules.fetch(id, {})).except(*malformed)
        issue.call("alerts", id, "Malformed SMF alert preferences omitted") if malformed.any?
        if unknown.include?(id) || unknown.include?(0)
          issue.call("alerts", id, "Content-specific or unsupported SMF alert rules omitted")
        end
        next if effective.empty?
        yield id, { "engine" => @engine, "rules" => effective }.merge(mapped(effective))
      end
    end

    # Group only the finite stock names so malformed duplicate rows and
    # unrelated per-topic overrides cannot expand this bounded read. Native
    # SQL collations may consider differently capitalised keys equivalent.
    def modern_rows(ids)
      keys = MODERN_RULES.keys.map { |key| "'#{key}'" }.join(",")
      rules, invalid = {}, {}
      @db.query(<<~SQL).rows.each do |id, key, count, value|
        SELECT id_member,BINARY alert_pref,COUNT(*),MIN(alert_value) FROM {prefix}user_alerts_prefs
        WHERE id_member IN (#{ids.join(',')}) AND BINARY alert_pref IN (#{keys})
        GROUP BY id_member,BINARY alert_pref
      SQL
        key = key.dup.force_encoding(Encoding::UTF_8)
        if count == 1 && self.class.valid_rules?(@engine, { key => value })
          (rules[id] ||= {})[key] = value
        else
          (invalid[id] ||= []) << key
        end
      end
      unknown = @db.query(<<~SQL).rows.flatten
        SELECT DISTINCT id_member FROM {prefix}user_alerts_prefs
        WHERE id_member IN (#{ids.join(',')}) AND (alert_pref IS NULL OR BINARY alert_pref NOT IN (#{keys}))
      SQL
      [rules, invalid, unknown]
    end

    # Frequency 0/3/4 disables immediate alert delivery, and type 4 disables
    # watched activity. Do not equate an email-only subscription with alerts.
    def mapped(rules)
      result = {}
      MAPPED.each do |key, pref|
        mask = rules[pref]
        next unless mask
        enabled = (mask & 1) == 1
        if key == "mention" || !enabled
          result[key] = enabled
        elsif rules.key?("msg_notify_pref") && rules.key?("msg_notify_type")
          result[key] = [1, 2].include?(rules["msg_notify_pref"]) && rules["msg_notify_type"] != 4
        end
      end
      result
    end

    def write_legacy(member, fields, rules, issue)
      unless has_columns?("members", ["id_member", "is_activated", "email_address", *LEGACY_COLUMNS])
        issue.call("alerts", member, "Legacy SMF notification storage incomplete")
        return false
      end
      theme = has_columns?("themes", THEME_COLUMNS)
      @db.require_transactional!(theme ? %w[members themes] : %w[members])
      defaults = LEGACY_COLUMNS.to_h { |key| [key, Integer(columns("members")[key], exception: false)] }
      existing = @db.query("SELECT #{LEGACY_COLUMNS.join(',')} FROM {prefix}members WHERE id_member=#{member} FOR UPDATE").rows
      if !fresh?(member) || existing != [defaults.values] || !self.class.valid_rules?(@engine, defaults)
        issue.call("alerts", member, "SMF member not fresh and disabled or already has preferences")
        return false
      end
      if theme && @db.query("SELECT id_theme FROM {prefix}themes WHERE id_member=#{member} AND variable='auto_notify' FOR UPDATE").rows.any?
        issue.call("alerts", member, "SMF member already has notification settings")
        return false
      end
      @db.update("members", "id_member", member, LEGACY_SILENT)
      if theme
        @db.insert("themes", id_member: member, id_theme: 1, variable: "auto_notify", value: "0")
      end
      if MAPPED.keys.any? { |key| fields.key?(key) }
        issue.call("alerts", member, "SMF 2.0 has no stock in-app alert preferences")
      end
      safe = LEGACY_SILENT.merge(theme ? { "auto_notify" => 0 } : {})
      if rules.any? { |key, value| safe[key] != value }
        issue.call("alerts", member, "SMF email notification settings differ from the protected source preferences")
      end
      true
    end

    def write_modern(member, fields, rules, issue)
      unless has_columns?("members", %w[id_member is_activated email_address]) && has_columns?("user_alerts_prefs", PREF_COLUMNS)
        issue.call("alerts", member, "SMF native alert storage incomplete")
        return false
      end
      @db.require_transactional!(%w[members user_alerts_prefs])
      explicit = @db.query("SELECT id_member FROM {prefix}user_alerts_prefs WHERE id_member=#{member} LIMIT 1 FOR UPDATE").rows
      unless fresh?(member) && explicit.empty?
        issue.call("alerts", member, "SMF member not fresh and disabled or already has preferences")
        return false
      end
      default, invalid, unknown = modern_rows([0])
      if invalid.fetch(0, []).any? || unknown.include?(0)
        issue.call("alerts", member, "Unsupported SMF notification defaults omitted from native restoration")
      end
      defaults = default.fetch(0, {})
      preferences = defaults.merge(rules)
      mapping = mapped(defaults).merge(mapped(rules)).merge(fields.slice(*MAPPED.keys))
      if unknown.include?(0)
        # A non-stock default could include board_notify_<id> or
        # topic_notify_<id>, which overrides our static alert masks in
        # CreatePost-Notify and may have its email bit set. Never activate
        # watched delivery against an ambiguous existing default.
        mapping.merge!("reply" => false, "new_topic" => false)
        issue.call("alerts", member, "Watched activity alerts disabled because native defaults have unsupported rules")
      end
      # Disable every stock email-capable transport, including values inherited
      # from member 0. Disable digest frequency as it can generate mail without
      # inspecting per-content masks. Only the supported immediate alert modes
      # are meaningful for migrated reply/new-topic preferences.
      native = MASKS.to_h { |key| [key, preferences.fetch(key, 0) & 1] }
      ALERT_ONLY.each { |key| native[key] = preferences[key] if preferences.key?(key) }
      MAPPED.each { |key, pref| native[pref] = mapping[key] ? 1 : 0 }
      PM_MASKS.each { |key| native[key] = 0 }
      %w[alert_timeout pm_notify].each { |key| native[key] = preferences[key] if preferences.key?(key) }
      native.merge!("announcements" => 0, "msg_receive_body" => 0, "msg_auto_notify" => 0)
      immediate = ["topic_notify", "board_notify"].any? { |pref| native[pref] == 1 }
      native["msg_notify_pref"] = immediate ? ([1, 2].include?(preferences["msg_notify_pref"]) ? preferences["msg_notify_pref"] : 1) : 0
      native["msg_notify_type"] = immediate && [1, 2, 3].include?(preferences["msg_notify_type"]) ? preferences["msg_notify_type"] : 3
      native.each { |key, value| @db.insert("user_alerts_prefs", id_member: member, alert_pref: key, alert_value: value) }
      if rules.any? { |key, value| native[key] != value }
        issue.call("alerts", member, "SMF native alert delivery settings differ from the protected source preferences")
      end
      true
    end
  end
end
