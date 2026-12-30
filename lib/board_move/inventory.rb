module BoardMove
  # Counts cover every base table with this prefix, including extensions.
  # Never read arbitrary table contents into the interchange format.
  class Inventory
    # Keep the optional source flags distinct from earlier copies recovered
    # from history. A saved catalog on its own says nothing about a live table.
    CATALOG_TABLES = {
      "inbox" => { "phpbb" => %w[privmsgs_rules], "smf" => %w[pm_rules], "mybb" => %w[buddyrequests] },
      "help" => { "mybb" => %w[helpsections helpdocs] },
      "calendar" => { "smf" => %w[calendar calendar_holidays], "mybb" => %w[calendars calendarpermissions events] },
      "activity" => { "smf" => %w[log_activity], "mybb" => %w[stats] },
      "smiley" => { "smf" => %w[smileys smiley_files] },
      "notice" => { "phpbb" => %w[config_text] },
      "reason" => { "phpbb" => %w[reports_reasons], "mybb" => %w[reportreasons] }
    }.freeze

    # A row count alone cannot show whether a column was used. Keep the
    # distinction between a partial mapping, a lookup and an unknown table.
    # Omitted fields still need the native backup in all three cases.
    TABLES = {
      "rubyboard" => %w[
        archive_identities avatars forum_rules forum_artworks forum_artwork_links forum_artwork_variants ranks imported_ranks imported_rank_holders board_settings imported_site_settings legacy_aliases topic_redirects categories conversation_archives conversation_ignores drafts draft_files
        forum_bans forum_grants forum_mutes forum_watches saved_searches forums groups import_references
        imported_access_records imported_smiley_records imported_inbox_records imported_notice_records imported_reason_records imported_activity_records imported_calendar_records imported_help_records imported_histories imported_image_originals imported_mail_drafts imported_mail_files imported_mail_groups imported_mail_folders imported_mail_filings imported_messages mail_thread_links imported_profile_values imported_recipients member_contacts member_ignores member_notes members memberships message_blocks moderation_events
        historical_poll_votes historical_post_edits poll_votes polls post_attachments post_citations post_images post_thanks
        post_revisions post_reviews posts private_messages read_marks report_appeals report_events report_evidences
        report_reasons report_resolutions reports sanctions topic_follows topics
      ],
      "phpbb" => %w[
        acl_groups acl_options acl_roles acl_roles_data acl_users config attachments banlist bookmarks
        drafts forums forums_watch groups log warnings reports reports_reasons poll_options poll_votes posts privmsgs privmsgs_folder privmsgs_to profile_fields profile_fields_data profile_lang profile_fields_lang topics topics_track forums_track
        topics_watch user_group users zebra
      ],
      "smf" => %w[
        attachments ban_groups ban_items board_permissions boards categories custom_fields themes log_actions log_comments
        user_likes log_reported log_reported_comments settings log_notify log_polls log_topics log_mark_read
        membergroups members messages moderator_groups moderators permission_profiles permissions
        personal_messages pm_labels pm_labeled_messages pm_recipients poll_choices polls topics
      ],
      "mybb" => %w[
        attachments banfilters banned settings forumpermissions forums forumsubscriptions moderators moderatorlog warnings warningtypes reportedcontent
        polls pollvotes posts privatemessages threads threadsread forumsread threadsubscriptions profilefields userfields usergroups users
      ]
    }.freeze

    # A display record can come from an older exporter or a previous
    # native host. Count actual rule sets separately from the table size.
    def self.notification_table?(engine, alerts)
      return false unless alerts && alerts["engine"] == engine

      keys = alerts.fetch("rules").keys
      if engine == "smf21"
        keys.any?
      elsif %w[phpbb31 phpbb32 phpbb33].include?(engine)
        keys.any? { |key| key.end_with?("_board", "_email", "_jabber") }
      else
        false
      end
    end

    # Keep older community_captured markers readable. A protected copy that
    # merely passed through a board cannot vouch for that board's live rows.
    def self.history_tables(engine, captured)
      community = CommunityHistory.definitions(engine).keys & captured.fetch("community", [])
      supported = case engine
      when "rubyboard" then %w[message_reports message_report_conflicts]
      when "mybb18" then %w[adminlog promotionlogs delayedmoderation massemails]
      when "phpbb31", "phpbb32", "phpbb33" then %w[notifications]
      when "smf20" then %w[log_boards log_subscribed log_spider_stats approval_queue log_member_notices]
      when "smf21" then %w[log_boards log_subscribed log_spider_stats user_alerts approval_queue log_member_notices]
      else []
      end
      community + (supported & captured.fetch("history", []))
    end

    def self.review(engine, tables, counts, notification_rules: 0, artwork: {}, thresholds: 0,
      captured: {})
      family = engine.delete("0-9")
      partial = TABLES.fetch(family) + ["rubyboard_history"]
      partial << "user_drafts" if engine == "smf21"
      if counts["history"].to_i.positive?
        partial.concat(history_tables(engine, captured))
      end
      CATALOG_TABLES.each do |kind, families|
        next unless counts["#{kind}_record"].to_i.positive?
        partial.concat(families.fetch(family, []) & captured.fetch(kind, []))
      end
      if notification_rules.positive?
        partial << "user_alerts_prefs" if engine == "smf21"
        partial << "user_notifications" if %w[phpbb31 phpbb32 phpbb33].include?(engine)
      end
      if counts["rank"].to_i.positive?
        partial << "ranks" if family == "phpbb"
        partial << "usertitles" if family == "mybb" && thresholds.positive?
      end
      if artwork["smiley"].to_i.positive?
        partial << (family == "smf" ? "smileys" : "smilies") unless family == "rubyboard"
        partial << "smiley_files" if engine == "smf21"
      end
      if artwork["icon"].to_i.positive? && family != "rubyboard"
        partial << (family == "smf" ? "message_icons" : "icons")
      end
      active = tables.select { |_, n| n.positive? }
      # Only compare like units. A MyBB PM has separate rows for the
      # sender and recipient. phpBB/MyBB forums include categories.
      pairs = {
        "topic" => family == "mybb" ? "threads" : "topics",
        "post" => family == "smf" ? "messages" : "posts",
        "member" => %w[phpbb mybb].include?(family) ? "users" : "members"
      }
      unmatched = {}
      pairs.each do |kind, table|
        next unless tables.key?(table)
        delta = tables[table] - counts.fetch(kind, 0)
        unmatched[table] = delta unless delta.zero?
      end
      { partial_mapping: active.slice(*partial), no_mapping: active.except(*partial),
        source_minus_package: unmatched }
    end

    def self.warning_counts(issues)
      issues.map do |issue|
        key = issue["kind"]
        key.is_a?(String) && /\A[a-z_]{1,48}\z/.match?(key) ? key : "other"
      end.tally.sort.to_h
    end

    def self.native(package, db, inbox_captured: 0, community_tables: [], history_tables: [])
      family = package.engine.delete("0-9")
      selected = {
        "inbox" => -> { inbox_captured.positive? },
        "help" => -> { BoardMove.preserve_help? },
        "calendar" => -> { BoardMove.preserve_calendar? },
        "activity" => -> { BoardMove.preserve_activity? },
        "smiley" => -> { BoardMove.preserve_smiley_catalog? },
        "notice" => -> { %w[phpbb31 phpbb32 phpbb33].include?(package.engine) && BoardMove.preserve_notices? },
        "reason" => -> { BoardMove.preserve_reasons? }
      }
      markers = community_tables.to_h { |name| [name, { community_captured: true }] }
      history_tables.each { |name| markers[name] = { history_captured: true } }
      CATALOG_TABLES.each do |kind, families|
        next unless families.key?(family) && selected.fetch(kind).call
        families.fetch(family).each do |name|
          next if name == "smiley_files" && package.engine != "smf21"
          markers[name] = { "#{kind}_captured".to_sym => true }
        end
      end
      db.table_names.each do |name|
        count = db.query("SELECT COUNT(*) FROM `{prefix}#{name}`").rows.first.first
        package.add("table", table: name, rows: count, **markers.fetch(name, {}))
      end
    end

    def self.rails(package)
      ApplicationRecord.connection_pool.with_connection do |db|
        db.tables.sort.each do |name|
          marker = if %w[message_reports message_report_conflicts].include?(name) && BoardMove.preserve_message_reports?
            { history_captured: true }
          else
            {}
          end
          package.add("table", table: name, rows: db.select_value("SELECT COUNT(*) FROM #{db.quote_table_name(name)}"), **marker)
        end
      end
    end

    def self.add_table!(tables, row, captured = nil)
      name, count = row.values_at("table", "rows")
      unless name.is_a?(String) && name.bytesize.between?(1, 255) && !tables.key?(name) && count.is_a?(Integer) && count >= 0
        raise Invalid, "Invalid or duplicate inventory entry"
      end
      tables[name] = count
      return unless captured
      (captured["history"] ||= []) << name if row["history_captured"] == true
      (captured["community"] ||= []) << name if row["community_captured"] == true
      CATALOG_TABLES.each do |kind, families|
        next unless row["#{kind}_captured"] == true && families.values.any? { |names| names.include?(name) }
        (captured[kind] ||= []) << name
      end
    end

    def self.report(path)
      package = Package.new(path)
      tables, issues, forums = {}, [], {}
      rules = Hash.new(0)
      help = { "section" => 0, "document" => 0, "language_pack" => 0 }
      catalogs = Set.new
      captured = {}
      calendar = { "holiday" => 0, "event" => 0, "calendar" => 0, "setting" => 0, "policy" => 0 }
      calendar_catalogs = Set.new
      reasons = { "reason" => 0, "description" => 0 }
      activity = { "daily" => 0, "totals" => 0 }
      activity_catalogs = {}
      inbox = { "rule" => 0, "buddy_request" => 0 }
      smileys = { "definition" => 0, "mapping" => 0, "setting" => 0 }
      smiley_catalogs = Set.new
      contact_notices = { "notice" => 0, "part" => 0 }
      reason_catalogs = Set.new
      restore_candidates = Hash.new(0)
      rule_targets = []
      thresholds = 0
      artwork = Hash.new(0)
      notices = 0
      native_notices = 0
      community = Hash.new(0)
      protected_counts = Hash.new(0)
      snapshots = Hash.new(0)
      archived_rows = Hash.new(0)
      package.each do |row|
        case row["type"]
        when "history"
          part = row.fetch("record")
          protected_counts[part.fetch("kind")] += 1
          if CommunityHistory::KINDS.include?(part["kind"])
            community["#{part["engine"]}.#{part["table"]}"] += 1
          end
          if part["kind"] == AccessSnapshot::KIND && part["id"] == 1
            snapshots[part["engine"]] += 1
            archived_rows[part["engine"]] += part.fetch("data").fetch("count")
          end
        when "inbox_record"
          inbox[row.fetch("kind")] += 1
        when "smiley_record"
          smileys[row.fetch("kind")] += 1
          smiley_catalogs << row.fetch("catalog")
        when "notice_record"
          contact_notices[row.fetch("kind")] += 1
          restore_candidates[["notices", row["engine"], row["catalog"]]] += 1 if row["kind"] == "notice"
        when "reason_record"
          reasons[row.fetch("kind")] += 1
          reason_catalogs << row.fetch("catalog")
        when "activity_record"
          activity[row.fetch("kind")] += 1
          catalog = row.fetch("catalog")
          summary = activity_catalogs[catalog] ||= { catalog: catalog, engine: row["engine"], kind: row["kind"], rows: 0 }
          summary[:rows] += 1
          restore_candidates[["activity", row["engine"], catalog]] += 1
        when "calendar_record"
          calendar[row.fetch("kind")] += 1
          calendar_catalogs << row.fetch("catalog")
          restore_candidates[["holidays", row["engine"], row["catalog"]]] += 1 if row["kind"] == "holiday"
        when "help_record"
          help[row["kind"]] += 1
          help["language_pack"] += 1 if row["language_pack"]
          catalogs << row["catalog"]
          restore_candidates[["help", row["engine"], row["catalog"]]] += 1
        when "forum_rule"
          rules[row["scope"]] += 1
          rule_targets << row["forum"] if row["forum"].positive?
        when "rank" then thresholds += 1 if RankRecord.validate!(row)["minimum"]
        when "rank_holder" then RankRecord.assignment!(row)
        when "artwork"
          artwork[ArtworkRecord.validate!(row).fetch("kind")] += 1
          package.bytes(row)
        when "artwork_link" then ArtworkRecord.link!(row)
        when "table" then add_table!(tables, row, captured)
        when "display"
          require_relative "display_record"
          alerts = DisplayRecord.validate!(row)["alerts"]
          notices += 1 if alerts
          native_notices += 1 if notification_table?(package.engine, alerts)
        when "issue" then issues << row.slice("kind", "id", "reason")
        when *Package::MEDIA then package.bytes(row)
        end
      end
      reader = BoardTransfer::Reader.new(package.discussions)
      current = nil
      reader.each do |row|
        if row["type"] == "forum"
          raise Invalid, "Duplicate forum" if forums.key?(row["id"])
          current = forums[row["id"]] = { "topic" => 0, "post" => 0 }
        else
          current[row["type"]] += 1
        end
      end
      raise Invalid, "Rules refer to a missing forum" unless rule_targets.all? { |id| forums.key?(id) }
      raise Invalid, "Discussion file changed" unless reader.digest == package.discussion_digest
      # Only identify the available sources. Eligibility depends on locked
      # destination data and can be determined only by a native rehearsal.
      copies = restore_candidates.sort.map do |(option, engine, catalog), count|
        { option: option, engine: engine, catalog: catalog, rows: count }
      end
      { source: package.engine, checksum: package.approval, packaged: package.counts, restore_candidates: copies,
        history_by_kind: protected_counts.sort.to_h,
        community_history: community.sort.to_h, access_snapshots: snapshots.sort.to_h, archived_access_rows: archived_rows.sort.to_h,
        forum_totals: forums, source_table_rows: tables, exclusions: issues,
        warnings_by_kind: warning_counts(issues), alert_settings: notices, notification_rules: native_notices,
        artwork: artwork, rank_thresholds: thresholds, forum_rules: rules,
        help_records: help.merge("catalogs" => catalogs.size),
        calendar_records: calendar.merge("catalogs" => calendar_catalogs.size),
        smiley_records: smileys.merge("catalogs" => smiley_catalogs.size),
        inbox_records: inbox, notice_records: contact_notices,
        reason_records: reasons.merge("catalogs" => reason_catalogs.size),
        activity_records: activity.merge("catalogs" => activity_catalogs.size),
        activity_catalogs: activity_catalogs.values.sort_by { |item| [item[:engine], item[:catalog]] },
        table_review: review(package.engine, tables, package.counts, notification_rules: native_notices,
          artwork: artwork, thresholds: thresholds, captured: captured) }
    end
  end
end
