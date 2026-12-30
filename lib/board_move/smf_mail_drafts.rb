require "cgi"
require "json"
require "set"
require_relative "mail_draft"

module BoardMove
  # SMF 2.1 stores unsent PM drafts in user_drafts (type 1). They are
  # owner-scoped and must never be projected into personal_messages.
  class SmfMailDrafts
    REQUIRED_COLUMNS = %w[id_draft id_member type id_board id_topic poster_time subject body to_list id_reply].freeze

    def initialize(db, engine)
      raise Invalid, "Unsupported SMF private draft profile" unless engine == "smf21"
      @db = db
      @reference_time = Time.now.to_i
    end

    def read(members:, issue:)
      return unless @db.table_names.include?("user_drafts")
      unless available_schema?
        issue.call("mail_draft", nil, "native private draft storage unsupported; omitted")
        return
      end
      owners = members.to_set
      after = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT id_draft,id_member,poster_time,subject,body,to_list,id_reply
          FROM {prefix}user_drafts WHERE type=1 AND id_draft>#{after} ORDER BY id_draft LIMIT 250
        SQL
        break if rows.empty?
        rows.each do |id, owner, time, subject, body, addresses, reply|
          row = read_row(id, owner, time, subject, body, addresses, reply, owners, issue)
          yield row if row
        end
        after = rows.last.first
      end
    end

    def write(row, issue:)
      id = row["id"]
      begin
        MailDraft.validate!(row)
      rescue Invalid
        return omit(issue, id, "invalid private draft; omitted")
      end
      return omit(issue, id, "native private draft storage unsupported; omitted") unless available_schema?
      return omit(issue, id, "native private draft feature disabled; omitted") if setting("drafts_pm_enabled") == "0"
      return omit(issue, id, "invalid native draft retention; omitted") unless retention_seconds
      return omit(issue, id, "future draft date; omitted") if row["time"] > @reference_time
      deadline = expiry(row.fetch("time"))
      if (deadline && deadline <= @reference_time) || (row["imported_until"] && row["imported_until"] <= @reference_time)
        return omit(issue, id, "draft outside native retention; omitted")
      end
      if row["imported_until"] && (!deadline || deadline > row["imported_until"])
        issue.call("mail_draft", id, "native private draft retention differs; review destination expiry")
      end

      subject = row.fetch("subject")
      body = row.fetch("body")
      if subject.length > 100 || subject.match?(/[[:cntrl:]]/) || body.match?(/[\u0000-\u0008\u000B-\u001F\u007F-\u009F]/) || body.match?(/\[[\/]?html\]/i)
        return omit(issue, id, "private draft text not safely representable; omitted")
      end
      encoded_subject = escape(subject)
      encoded_body = escape(body).gsub("\n", "<br>")
      addresses = JSON.generate("to" => row.fetch("to"), "bcc" => row.fetch("bcc"))
      if encoded_subject.length > 255 || encoded_body.length > 65_534 || addresses.length > 255 ||
          !stores_text?("subject", encoded_subject) || !stores_text?("body", encoded_body) || !stores_text?("to_list", addresses)
        return omit(issue, id, "private draft exceeds native text or address capacity; omitted")
      end
      members = ([row.fetch("member")] + row.fetch("to") + row.fetch("bcc")).uniq.sort
      known = @db.query("SELECT id_member FROM {prefix}members WHERE id_member IN (#{members.join(',')}) ORDER BY id_member").rows.flatten
      return omit(issue, id, "private draft account unavailable on destination; omitted") unless members == known

      reply = row.fetch("reply", 0)
      if reply.positive? && !incoming_reply?(reply, row.fetch("member"))
        issue.call("mail_draft", id, "draft reply unavailable; link omitted")
        reply = 0
      end
      @db.require_transactional!(["user_drafts"])
      native_id = @db.insert("user_drafts", id_member: row.fetch("member"), type: 1, id_topic: 0, id_board: 0,
        id_reply: reply, poster_time: row.fetch("time"), subject: encoded_subject, body: encoded_body, to_list: addresses)
      yield native_id, deadline if block_given?
      true
    end

    private

    def available_schema?
      return false unless @db.table_names.include?("user_drafts")
      @columns ||= @db.query(<<~SQL).rows.to_h { |name, charset, limit| [name, [charset, limit]] }
        SELECT COLUMN_NAME,CHARACTER_SET_NAME,CHARACTER_MAXIMUM_LENGTH FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}user_drafts'
      SQL
      (self.class::REQUIRED_COLUMNS - @columns.keys).empty?
    end

    def read_row(id, owner, time, subject, body, addresses, reply, members, issue)
      unless members.include?(owner) && MailDraft.id?(owner) && MailDraft.timestamp?(time)
        return omit(issue, id, "private draft owner or timestamp unavailable; omitted", read: true)
      end
      unless retention_seconds
        return omit(issue, id, "invalid native draft retention; omitted", read: true)
      end
      deadline = expiry(time)
      if deadline && deadline <= @reference_time
        return omit(issue, id, "draft outside native retention; omitted", read: true)
      end
      if time > @reference_time
        return omit(issue, id, "future draft date; omitted", read: true)
      end
      unless [subject, body].all? { |text| text.is_a?(String) && text.valid_encoding? }
        return omit(issue, id, "invalid private draft text; omitted", read: true)
      end
      if [subject, body].any? { |text| ambiguous_backslash?(text) }
        issue.call("mail_draft", id, "native editor normalizes ambiguous backslashes")
      end
      to, bcc = read_addresses(addresses, members, id, issue)
      row = { "id" => id, "member" => owner, "time" => time, "subject" => decode(subject),
        "body" => decode(body, multiline: true), "to" => to, "bcc" => bcc }
      if deadline && MailDraft.timestamp?(deadline)
        row["imported_until"] = deadline
      elsif deadline
        issue.call("mail_draft", id, "native draft expiry outside supported date range; deadline omitted")
      end
      if reply != 0
        if MailDraft.id?(reply) && incoming_reply?(reply, owner)
          row["reply"] = reply
        else
          issue.call("mail_draft", id, "draft reply unavailable; link omitted")
        end
      end
      MailDraft.validate!(row)
    rescue Invalid
      omit(issue, id, "invalid private draft; omitted", read: true)
    end

    def read_addresses(raw, members, id, issue)
      return [[], []] if raw == ""
      data = JSON.parse(raw, max_nesting: 3, allow_duplicate_key: false) if raw.is_a?(String) && raw.valid_encoding?
      return [[], []] if data == [] || data == {}
      unless data.is_a?(Hash) && (data.keys - %w[to bcc]).empty?
        issue.call("mail_draft", id, "invalid native draft addresses; omitted")
        return [[], []]
      end
      rejected = !%w[to bcc].all? { |kind| data.key?(kind) }
      lists = %w[to bcc].map do |kind|
        values = data.fetch(kind, [])
        if values.is_a?(Hash) && values.keys.all? { |key| /\A(?:0|[1-9][0-9]*)\z/.match?(key) }
          values = values.values
        end
        unless values.is_a?(Array)
          rejected = true
          next []
        end
        values.filter_map do |value|
          next if value == "" || value == "0" || value == 0
          address = value.is_a?(String) && /\A[0-9]+\z/.match?(value) ? Integer(value, 10) : value
          if MailDraft.id?(address) && members.include?(address)
            address
          else
            rejected = true
            nil
          end
        end
      end
      to, bcc = lists
      duplicate = (to + bcc).uniq.size != to.size + bcc.size
      # When a legacy form addressed someone both ways, stock SMF's editor
      # prefers BCC. Preserve the stronger privacy flag.
      to, bcc = to.uniq - bcc, bcc.uniq
      if rejected || duplicate
        issue.call("mail_draft", id, "unknown or repeated draft addresses omitted")
      end
      [to, bcc]
    rescue JSON::ParserError, ArgumentError
      issue.call("mail_draft", id, "invalid native draft addresses; omitted")
      [[], []]
    end

    def incoming_reply?(id, owner)
      return false unless %w[personal_messages pm_recipients].all? { |table| @db.table_names.include?(table) }
      # The saved draft does not store a folder. The native reopen command
      # defaults to inbox and can safely reload only an owned incoming PM.
      @db.query(<<~SQL).rows.any?
        SELECT 1 FROM {prefix}pm_recipients r JOIN {prefix}personal_messages p ON p.id_pm=r.id_pm
        WHERE r.id_pm=#{Integer(id)} AND r.id_member=#{Integer(owner)} AND r.deleted=0 LIMIT 1
      SQL
    end

    def setting(key)
      @settings ||= {}
      return @settings[key] if @settings.key?(key)
      @settings[key] = if @db.table_names.include?("settings")
        @db.query("SELECT value FROM {prefix}settings WHERE variable='#{key}'").rows.dig(0, 0)
      end
    end

    def retention_seconds
      value = setting("drafts_keep_days")
      return 0 if value.nil? || value == ""
      return nil unless /\A[0-9]+\z/.match?(value.to_s)
      value.to_i * 86_400
    end

    def expiry(time)
      seconds = retention_seconds
      time + seconds if seconds&.positive?
    end

    def decode(text, multiline: false)
      # Mirrors the editable draft path's one layer of stripping. Avoid
      # decoding recursively: an authored literal entity must stay literal.
      text = text.gsub(/\\(?:.|\n)?/m) { |part| part.length == 1 ? "" : part[1] == "0" ? "\0" : part[1] }
      text = text.gsub("<br>", "\n") if multiline
      CGI.unescapeHTML(text.gsub("&nbsp;", " "))
    end

    def ambiguous_backslash?(text)
      text.scan(/\\+/).any? { |slashes| slashes.length.odd? }
    end

    def escape(text)
      # Native editor calls stripslashes when it reopens the draft. Double
      # backslashes before storage so literal paths survive that operation.
      CGI.escapeHTML(text).gsub("\\") { "\\\\" }
    end

    def stores_text?(column, text)
      charset, limit = @columns.fetch(column)
      return false if limit && text.length > limit
      return true if charset == "utf8mb4"
      return text.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      return false unless charset&.match?(/\A[a-zA-Z0-9_]+\z/)
      converted = @db.query("SELECT CONVERT(CONVERT(CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) USING #{charset}) USING utf8mb4)").rows.dig(0, 0)
      converted == text
    end

    def omit(issue, id, reason, read: false)
      issue.call("mail_draft", id, reason)
      read ? nil : false
    end
  end
end
