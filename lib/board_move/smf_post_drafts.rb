require_relative "smf_mail_drafts"
require_relative "post_draft"

module BoardMove
  # Shares the native SMF draft storage, text escaping and retention rules
  # with private mail drafts, while using exclusively the type=0 post rows.
  class SmfPostDrafts < SmfMailDrafts
    REQUIRED_COLUMNS = %w[id_draft id_member type id_board id_topic poster_time subject body].freeze
    PRESENTATION_FIELDS = { "locked" => 0, "is_sticky" => 0, "smileys_enabled" => 1, "icon" => "xx" }.freeze
    STOCK_ICONS = %w[xx thumbup thumbdown exclamation question lamp smiley angry cheesy grin sad wink poll].freeze
    attr_reader :presentation_result
    # The named stock BBC tags that could change the meaning of plain or
    # Markdown text if carried into SMF's BBCode-only composer.
    BBC_TAGS = %w[abbr acronym anchor attach b bdo black blue br center chrissy code color cowsay email flash float font ftp
      glow green hr html i img iurl justify kissy left li list ltr me member move nobbc php pre quote red right rtl s
      shadow size sub sup table td time tr tt u url white youtube].freeze
    BBC_MARKUP = /\[(?:\/?(?:#{BBC_TAGS.join('|')})(?=[=\s\]])|[*@+x#o0](?=\]))/i
    UNSAFE_BBC = /\[\/?(?:html|attach|member)(?=[=\s\]])/i
    # HTML's legacy named character references may also be consumed without
    # their semicolon in a textarea. Numeric references behave the same way.
    LEGACY_ENTITIES = %w[AElig AMP Aacute Acirc Agrave Aring Atilde Auml COPY Ccedil ETH Eacute Ecirc Egrave Euml GT Iacute Icirc Igrave Iuml
      LT Ntilde Oacute Ocirc Ograve Oslash Otilde Ouml QUOT REG THORN Uacute Ucirc Ugrave Uuml Yacute aacute acirc acute aelig agrave
      amp aring atilde auml brvbar ccedil cedil cent copy curren deg divide eacute ecirc egrave eth euml frac12 frac14 frac34 gt iacute
      icirc iexcl igrave iquest iuml laquo lt macr micro middot nbsp not ntilde oacute ocirc ograve ordf ordm oslash otilde ouml para
      plusmn pound quot raquo reg sect shy sup1 sup2 sup3 szlig thorn times uacute ucirc ugrave uml uuml yacute yen yuml].freeze
    EDITOR_ENTITY = /&(?:\#(?:[0-9]|[xX][0-9a-fA-F])|[a-zA-Z][a-zA-Z0-9]+;|#{LEGACY_ENTITIES.join('|')})/

    # Native ReadDraft and draft lists enforce this same age cutoff, even
    # before the scheduled deletion task runs.
    def configured_deadline(time)
      deadline = expiry(time)
      deadline if PostDraft.timestamp?(deadline)
    end

    def read(members:, forums:, topics:, issue:)
      return unless @db.table_names.include?("user_drafts")
      unless available_schema?
        issue.call("draft", nil, "native forum draft storage unsupported; omitted")
        return
      end
      presentation = PRESENTATION_FIELDS.keys & @columns.keys
      fields = (%w[id_draft id_member id_board id_topic poster_time subject body] + presentation).join(",")
      owners, boards, threads = members.to_set, forums.to_set, topics.to_set
      after = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT #{fields} FROM {prefix}user_drafts WHERE type=0 AND id_draft>#{after} ORDER BY id_draft LIMIT 250
        SQL
        break if rows.empty?
        rows.each do |id, owner, forum, topic, time, subject, body, *flags|
          unless owners.include?(owner) && boards.include?(forum) && (topic == 0 || threads.include?(topic)) && paired_destination?(forum, topic)
            omit(issue, id, "draft owner or forum destination unavailable; omitted")
            next
          end
          row = read_post(id, owner, forum, topic, time, subject, body, issue)
          next unless row
          original = presentation.zip(flags).to_h
          if original != PRESENTATION_FIELDS.slice(*presentation)
            captured = original.select { |field, value| PostDraft.valid_smf_presentation_field?(field, value) }
            issue.call("draft", id, "malformed native draft presentation fields omitted") if captured.size != original.size
            if captured.any?
              row["smf_presentation"] = captured
              issue.call("draft", id, "native draft presentation or moderator flags retained privately for review")
            end
          end
          yield row
        end
        after = rows.last.first
      end
    end

    def write(row, issue:, restore_presentation: false)
      @presentation_result = nil
      id = row["id"]
      begin
        PostDraft.validate!(row)
      rescue Invalid
        return omit(issue, id, "invalid forum draft; omitted")
      end
      return omit(issue, id, "native forum draft storage unsupported; omitted") unless available_schema?
      return omit(issue, id, "native forum drafts disabled; omitted") if setting("drafts_post_enabled") == "0"
      return omit(issue, id, "invalid native draft retention; omitted") unless retention_seconds
      return omit(issue, id, "future draft date; omitted") if row["time"] > @reference_time
      deadline = expiry(row.fetch("time"))
      if (deadline && deadline <= @reference_time) || (row["expires_at"] && row["expires_at"] <= @reference_time)
        return omit(issue, id, "draft outside native retention; omitted")
      end
      if row["expires_at"] && (!deadline || deadline > row["expires_at"])
        issue.call("draft", id, "native forum draft retention differs; review destination expiry")
      end

      subject, body = row.values_at("subject", "body")
      # ReadDraft(type=0) writes its decoded body straight into the stock
      # editor textarea. Reject an ending textarea tag rather than placing
      # active markup on a later native page. Literal entities or an initial
      # newline are parsed by the browser. Native ReadDraft also translates
      # a literal <br> into a newline and treats a stored '0' as empty.
      if subject.length > 100 || subject.match?(/[[:cntrl:]]/) || body.match?(/[\u0000-\u0008\u000B-\u001F\u007F-\u009F]/) ||
          body.match?(UNSAFE_BBC) || body.match?(%r{</\s*textarea\b}i) || body.match?(EDITOR_ENTITY) ||
          body.start_with?("\n") || body.include?("<br>") || [subject, body].include?("0")
        return omit(issue, id, "forum draft text not safely representable in native editor; omitted")
      end
      if row["markup"] != "bbcode"
        return omit(issue, id, "literal BBCode-like draft text cannot preserve its mode; omitted") if body.match?(BBC_MARKUP)
        issue.call("draft", id, "Markdown draft text retained without native Markdown mode") if row["markup"] == "markdown"
      end
      encoded_subject = escape(subject)
      encoded_body = escape(body).gsub("\n", "<br>")
      if encoded_subject.length > 255 || encoded_body.length > max_body_length ||
          !stores_text?("subject", encoded_subject) || !stores_text?("body", encoded_body)
        return omit(issue, id, "forum draft exceeds native text capacity or encoding; omitted")
      end
      owner, forum, topic = row.values_at("member", "forum", "topic")
      unless @db.query("SELECT 1 FROM {prefix}members WHERE id_member=#{owner} LIMIT 1").rows.any? && paired_destination?(forum, topic)
        return omit(issue, id, "forum draft account or destination unavailable; omitted")
      end
      if %w[question options days].any? { |key| !row[key].to_s.empty? }
        issue.call("draft", id, "native forum drafts have no poll fields; omitted")
      end
      @db.require_transactional!(["user_drafts"])
      fields = presentation_fields(row, restore: restore_presentation, issue: issue)
      native = @db.insert("user_drafts", id_member: owner, type: 0, id_board: forum, id_topic: topic,
        poster_time: row.fetch("time"), subject: encoded_subject, body: encoded_body,
        **fields.transform_keys(&:to_sym))
      if restore_presentation && row["smf_presentation"] && fields.any?
        actual = @db.query("SELECT #{fields.keys.join(',')} FROM {prefix}user_drafts WHERE id_draft=#{Integer(native)} AND type=0").rows
        raise Invalid, "Native forum draft presentation could not be verified" unless actual == [fields.values]
        @presentation_result = fields
      end
      native
    end

    private

    # Preserve the source moderation intent privately. A disabled imported
    # account might later regain local privileges, so never preselect a
    # moderator action in the destination editor. Restore only safe local
    # composer choices when explicitly authorized by the protected move.
    def presentation_fields(row, restore:, issue:)
      fields = PRESENTATION_FIELDS.select { |field, _| @columns.key?(field) }
      original = row["smf_presentation"]
      return fields unless original && restore
      smileys = original["smileys_enabled"]
      fields["smileys_enabled"] = smileys if fields.key?("smileys_enabled") && [0, 1].include?(smileys)
      icon = original["icon"]
      if fields.key?("icon") && STOCK_ICONS.include?(icon) && stock_icon?(icon, row.fetch("forum")) && stores_text?("icon", icon)
        fields["icon"] = icon
      end
      if original.any? { |field, value| fields[field] != value }
        issue.call("draft", row["id"], "unsupported native draft presentation or moderator flags retained privately")
      end
      fields
    end

    # In stock SMF the default icon catalogue is built in. When custom
    # icons are enabled, only a unique registered stock slug in the
    # destination board's catalogue is eligible. Never replay a custom
    # filename or infer that differently named images have the same meaning.
    def stock_icon?(icon, forum)
      return true if icon == "xx"
      return false unless @db.table_names.include?("settings")
      mode = @db.query("SELECT value FROM {prefix}settings WHERE BINARY variable='messageIcons_enable'").rows
      return true if mode.empty? || mode == [["0"]] || mode == [[""]]
      return false unless mode == [["1"]] && @db.table_names.include?("message_icons")
      columns = @db.query("SHOW COLUMNS FROM {prefix}message_icons").rows.map(&:first)
      return false unless (%w[filename id_board] - columns).empty?
      @db.query(<<~SQL).rows.one?
        SELECT filename FROM {prefix}message_icons
        WHERE BINARY filename='#{icon}' AND id_board IN (0,#{Integer(forum)})
      SQL
    end

    def read_post(id, owner, forum, topic, time, subject, body, issue)
      unless PostDraft.timestamp?(time) && [subject, body].all? { |text| text.is_a?(String) && text.valid_encoding? }
        return omit(issue, id, "invalid native forum draft; omitted")
      end
      return omit(issue, id, "invalid native draft retention; omitted") unless retention_seconds
      return omit(issue, id, "future draft date; omitted") if time > @reference_time
      deadline = expiry(time)
      return omit(issue, id, "draft outside native retention; omitted") if deadline && deadline <= @reference_time
      if [subject, body].any? { |text| ambiguous_backslash?(text) }
        issue.call("draft", id, "native editor normalizes ambiguous backslashes")
      end
      row = { "id" => id, "member" => owner, "forum" => forum, "topic" => topic, "time" => time,
        "subject" => decode(subject), "body" => decode(body).gsub("<br>", "\n"), "markup" => "bbcode" }
      if deadline && PostDraft.timestamp?(deadline)
        row["expires_at"] = deadline
      elsif deadline
        issue.call("draft", id, "native draft expiry outside supported date range; deadline omitted")
      end
      PostDraft.validate!(row)
    rescue Invalid
      omit(issue, id, "invalid native forum draft; omitted")
    end

    def paired_destination?(forum, topic)
      return false unless PostDraft.positive?(forum) && (topic == 0 || PostDraft.positive?(topic)) && @db.table_names.include?("boards")
      return false unless @db.query("SELECT 1 FROM {prefix}boards WHERE id_board=#{forum} LIMIT 1").rows.any?
      topic == 0 || (@db.table_names.include?("topics") && @db.query("SELECT 1 FROM {prefix}topics WHERE id_topic=#{topic} AND id_board=#{forum} LIMIT 1").rows.any?)
    end

    def max_body_length
      configured = setting("max_messageLength").to_s
      /\A[0-9]+\z/.match?(configured) ? [65_534, configured.to_i].max : 65_534
    end

    def omit(issue, id, reason)
      issue.call("draft", id, reason)
      nil
    end
  end
end
