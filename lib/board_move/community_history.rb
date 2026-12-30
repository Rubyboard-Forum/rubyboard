require "securerandom"

module BoardMove
  # These records can explain old decisions. They must never grant a role,
  # run a parser, send an invitation or make a scheduled announcement live.
  class CommunityHistory
    Definition = Data.define(:kind, :keys, :columns, :time, :links, :optional) do
      def references(fields)
        links.filter_map do |name, column|
          id = fields[column]
          [name.to_s, id] if HistoryRecord.id?(id)
        end.to_h
      end

      def timestamp(fields)
        value = fields[time]
        HistoryRecord.timestamp?(value) ? value : 0
      end
    end

    def self.record(kind, key, fields, time: nil, optional: [], **links)
      keys = Array(key)
      Definition.new(kind, keys, keys + fields + optional, time, links, optional)
    end
    private_class_method :record

    PHPBB = {
      "words" => record("word_rule", "word_id", %w[word replacement]),
      "disallow" => record("name_rule", "disallow_id", %w[disallow_username]),
      "bbcodes" => record("editor_code", "bbcode_id", %w[bbcode_tag bbcode_helpline display_on_posting bbcode_match bbcode_tpl]),
      "forums" => record("forum_layout", "forum_id", %w[forum_name forum_desc],
        forum: "forum_id", optional: %w[parent_id forum_desc_uid forum_desc_bitfield forum_desc_options forum_link
          forum_style forum_image forum_topics_per_page forum_type forum_status forum_flags display_on_index
          enable_indexing enable_icons enable_prune prune_days prune_viewed prune_freq display_subforum_list
          display_subforum_limit forum_options enable_shadow_prune prune_shadow_days prune_shadow_freq]),
      "topics" => record("topic_details", "topic_id", %w[forum_id topic_time], topic: "topic_id",
        forum: "forum_id", time: "topic_time", optional: %w[topic_time_limit topic_type topic_status
          topic_last_view_time topic_bumped topic_bumper poll_length poll_last_vote poll_vote_change])
    }.freeze

    MYBB = {
      "announcements" => record("announcement", "aid", %w[fid uid subject message startdate enddate allowhtml allowmycode allowsmilies],
        actor: "uid", forum: "fid", time: "startdate"),
      "reputation" => record("reputation", "rid", %w[uid adduid pid reputation dateline comments],
        member: "uid", actor: "adduid", post: "pid", time: "dateline"),
      "threadratings" => record("topic_rating", "rid", %w[tid uid rating], topic: "tid", member: "uid"),
      "threadprefixes" => record("topic_prefix", "pid", %w[prefix displaystyle forums groups]),
      "threads" => record("topic_details", "tid", %w[fid], topic: "tid", forum: "fid",
        optional: %w[prefix numratings totalratings notes]),
      "forums" => record("forum_layout", "fid", %w[name description], forum: "fid",
        optional: %w[linkto type pid disporder active open allowhtml allowmycode allowsmilies allowimgcode
          allowvideocode allowpicons allowtratings usepostcounts usethreadcounts requireprefix showinjump
          style overridestyle defaultdatecut defaultsortby defaultsortorder]),
      "polls" => record("poll_settings", "pid", %w[tid dateline timeout closed multiple public],
        topic: "tid", time: "dateline", optional: %w[maxoptions]),
      "badwords" => record("word_rule", "bid", %w[badword replacement], optional: %w[regex]),
      "mycode" => record("editor_code", "cid", %w[title description regex replacement active parseorder]),
      "groupleaders" => record("group_leader", "lid", %w[gid uid canmanagemembers canmanagerequests],
        member: "uid", optional: %w[caninvitemembers]),
      "joinrequests" => record("group_request", "rid", %w[uid gid reason dateline], member: "uid",
        time: "dateline", optional: %w[invite])
    }.freeze

    SMF = {
      "group_moderators" => record("group_leader", %w[id_group id_member], [], member: "id_member"),
      "log_group_requests" => record("group_request", "id_request", %w[id_member id_group time_applied reason],
        member: "id_member", actor: "id_member_acted", time: "time_applied",
        optional: %w[status id_member_acted member_name_acted time_acted act_reason]),
      "categories" => record("category_layout", "id_cat", %w[name cat_order can_collapse], optional: %w[description]),
      "boards" => record("forum_layout", "id_board", %w[name description id_cat], forum: "id_board",
        optional: %w[id_parent child_level board_order count_posts id_theme override_theme redirect]),
      "topics" => record("topic_details", "id_topic", %w[id_board], topic: "id_topic", forum: "id_board",
        optional: %w[id_poll id_previous_board id_previous_topic redirect_expires id_redirect_topic locked]),
      "polls" => record("poll_settings", "id_poll", %w[voting_locked max_votes expire_time hide_results change_vote id_member],
        member: "id_member", optional: %w[guest_vote reset_poll poster_name])
    }.freeze

    SMF21 = SMF.merge(
      "mentions" => record("mention", %w[content_id content_type id_mentioned], %w[id_member time],
        member: "id_mentioned", actor: "id_member", time: "time")
    ).freeze
    # These are inert definitions, never a set of instructions for the new
    # installation. Keep them behind a separate choice from community history.
    PHPBB_CONFIGURATION = {
      "teampage" => record("staff_directory", "teampage_id", %w[group_id teampage_name teampage_position teampage_parent]),
      "extension_groups" => record("upload_group", "group_id", %w[group_name cat_id download_mode],
        optional: %w[allow_group upload_icon max_filesize allowed_forums allow_in_pm]),
      "extensions" => record("upload_extension", "extension_id", %w[group_id extension])
    }.freeze

    SMF_CONFIGURATION = {
      "subscriptions" => record("paid_plan", "id_subscribe", %w[name description cost length id_group],
        optional: %w[add_groups active repeatable allow_partial reminder email_complete])
    }.freeze

    MYBB_CONFIGURATION = {
      "attachtypes" => record("upload_type", "atid", %w[name mimetype extension],
        optional: %w[maxsize icon enabled forcedownload groups forums avatarfile]),
      "adminoptions" => record("admin_note", "uid", %w[notes], member: "uid"),
      "adminviews" => record("admin_view", "vid", %w[uid title type], member: "uid",
        optional: %w[visibility fields conditions custom_profile_fields sortby sortorder perpage view_type]),
      "modtools" => record("moderation_tool", "tid", %w[name description type],
        optional: %w[forums groups postoptions threadoptions]),
      "questions" => record("signup_question", "qid", %w[question active]),
      "warninglevels" => record("warning_level", "lid", %w[percentage action]),
      "warningtypes" => record("warning_type", "tid", %w[title points expirationtime]),
      "promotions" => record("promotion_rule", "pid", %w[title description enabled],
        optional: %w[logging posts posttype threads threadtype registered registeredtype online onlinetype
          reputations reputationtype referrals referralstype warnings warningstype requirements
          originalusergroup newusergroup usergrouptype]),
      "templategroups" => record("template_group", "gid", %w[prefix title], optional: %w[isdefault]),
      "templatesets" => record("template_set", "sid", %w[title]),
      "templates" => record("design_template", "tid", %w[title template sid], time: "dateline",
        optional: %w[version status dateline]),
      "themes" => record("design_theme", "tid", %w[name pid], optional: %w[def properties stylesheets allowedgroups]),
      "themestylesheets" => record("design_style", "sid", %w[name tid stylesheet], optional: %w[attachedto lastmodified])
    }.freeze

    CONFIGURATION = {
      "phpbb30" => PHPBB_CONFIGURATION, "phpbb31" => PHPBB_CONFIGURATION,
      "phpbb32" => PHPBB_CONFIGURATION, "phpbb33" => PHPBB_CONFIGURATION,
      "smf20" => SMF_CONFIGURATION, "smf21" => SMF_CONFIGURATION, "mybb18" => MYBB_CONFIGURATION
    }.freeze

    TABLES = CONFIGURATION.to_h do |profile, config|
      base = case profile
      when "mybb18" then MYBB
      when "smf20" then SMF
      when "smf21" then SMF21
      else PHPBB
      end
      [profile, base.merge(config).freeze]
    end.freeze
    KINDS = TABLES.values.flat_map { |tables| tables.values.map(&:kind) }.uniq.freeze
    PAGE = 128

    def self.definitions(engine) = TABLES.fetch(engine, {})

    def self.ordinal?(table, definition)
      # MyBB stores group settings under negative UIDs and its defaults
      # under zero. Keep those original signed keys inside the record.
      definition.keys.size > 1 || table == "adminoptions"
    end

    def self.validate!(row)
      definition = definitions(row["engine"])[row["table"]]
      data = row.fetch("data")
      unless definition && row["kind"] == definition.kind && !row.key?("expires") &&
          definition.keys.all? { |key| data[key].is_a?(Integer) || (key == "content_type" && data[key].is_a?(String)) } &&
          (data.keys - definition.columns).empty? && (definition.columns - definition.optional - data.keys).empty? &&
          definition.timestamp(data) == row["time"] && definition.references(data) == row["original"] &&
          (ordinal?(row["table"], definition) || data[definition.keys.first] == row["id"])
        raise Invalid, "Invalid community history record"
      end
    end

    def initialize(db, engine)
      @db, @engine = db, engine
    end

    def export(package, links:, skip: nil)
      community = BoardMove.preserve_community?
      configuration = BoardMove.preserve_configuration?
      return [] unless community || configuration
      settings = CONFIGURATION.fetch(@engine)
      package.history_key
      origin = SecureRandom.hex(16)
      self.class.definitions(@engine).filter_map do |table, definition|
        next unless settings.key?(table) ? configuration : community
        next unless @db.table_names.include?(table)
        total = 0
        each_row(table, definition) do |fields|
          total += 1
          next if skip&.call(table, fields)
          # Stable native IDs are preferable. Composite keys stay intact in
          # the payload, with an ordinal scoped to this table and origin.
          id = self.class.ordinal?(table, definition) ? total : fields.fetch(definition.keys.first)
          row = { "kind" => definition.kind, "table" => table, "id" => id,
            "time" => definition.timestamp(fields), "data" => fields }.merge(definition.references(fields))
          record = HistoryRecord.build(row, engine: @engine, origin: origin)
          retained = HistoryRecord.remap(record) { |key, value| value if links.fetch(key).include?(value) }
          raise Invalid, "Community record omitted" unless package.add_history(retained, preserved: true)
        end
        table if total.positive?
      end
    end

    private

    def each_row(table, definition)
      available = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.map(&:first)
      columns = definition.columns & available
      missing = definition.columns - definition.optional - columns
      unless missing.empty?
        return if @db.query("SELECT 1 FROM {prefix}#{table} LIMIT 1").rows.empty?
        raise Invalid, "Check the #{table} columns before retaining community history"
      end
      # Keep parser expressions, templates and moderator notes as plain text.
      # Never select password fields, IP addresses or arbitrary plugin columns.
      names = columns.map { |name| "`#{name}`" }.join(",")
      order = definition.keys.map { |name| "`#{name}`" }.join(",")
      expected = @db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.first.first
      seen = 0
      cursor = nil
      loop do
        condition = cursor ? "WHERE (#{order}) > (#{cursor})" : ""
        rows = @db.query("SELECT #{names} FROM {prefix}#{table} #{condition} ORDER BY #{order} LIMIT #{PAGE}").rows
        rows.each do |values|
          seen += 1
          raise Invalid, "Unexpected community row count" if seen > expected
          yield columns.zip(values).to_h
        end
        break if rows.size < PAGE
        cursor = rows.last.first(definition.keys.size).map { |part| key_value(part) }.join(",")
      end
      raise Invalid, "Incomplete community history for #{table}" unless seen == expected
    end

    # SMF uses a text component in its compound mention key. Preserve its
    # native ordering without interpolating source text into SQL.
    def key_value(part)
      case part
      when Integer then part.to_s
      when String then "CONVERT(X'#{part.unpack1("H*")}' USING utf8mb4)"
      else raise Invalid, "Missing community history key"
      end
    end
  end
end
