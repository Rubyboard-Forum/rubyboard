require "cgi"
require "strscan"
require_relative "mail_draft"

module BoardMove
  # Stock phpBB stores private and forum drafts in one table. Its PM
  # compose screen recognizes only owner-scoped rows with both IDs zero.
  class PhpbbMailDrafts
    COLUMNS = %w[draft_id user_id topic_id forum_id save_time draft_subject draft_message].freeze
    MAX_STORED_SUBJECT = 24_576
    MAX_STORED_BODY = 6_000_000
    XML_NAME = /[A-Za-z_][A-Za-z0-9_.:-]*/
    XML_OPEN = /<(#{XML_NAME})(?:[ \t\r\n]+#{XML_NAME}[ \t\r\n]*=[ \t\r\n]*(?:"[^"<]*"|'[^'<]*'))*[ \t\r\n]*(\/?)>/
    XML_CLOSE = /<\/(#{XML_NAME})[ \t\r\n]*>/
    XML_CONTROLS = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\uFFFE\uFFFF]/

    def initialize(db, engine)
      raise Invalid, "Unsupported phpBB private draft profile" unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
      @db, @engine, @columns, @text_columns = db, engine, {}, {}
    end

    def read(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      return unless available?(issue: issue)
      last = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT draft_id,user_id,save_time,
            CASE WHEN OCTET_LENGTH(draft_subject)<=#{MAX_STORED_SUBJECT} THEN draft_subject ELSE NULL END,
            CASE WHEN OCTET_LENGTH(draft_message)<=#{MAX_STORED_BODY} THEN draft_message ELSE NULL END
          FROM {prefix}drafts WHERE topic_id=0 AND forum_id=0 AND draft_id>#{last}
          ORDER BY draft_id LIMIT 20
        SQL
        break if rows.empty?
        rows.each do |id, member, time, subject, body|
          unless member_id?(member) && members.include?(member)
            issue.call("mail_draft", id, "source private draft owner unavailable")
            next
          end
          subject = decode_text(subject)
          body = decode_body(body)
          row = { "id" => id, "member" => member, "time" => time, "subject" => subject, "body" => body, "to" => [], "bcc" => [] }
          begin
            MailDraft.validate!(row)
          rescue Invalid
            issue.call("mail_draft", id, "invalid or unrepresentable source private draft omitted")
            next
          end
          yield row
        end
        break if rows.size < 20
        id = rows.last.first
        unless MailDraft.id?(id) && id > last
          issue.call("mail_draft", nil, "invalid native private draft cursor; remaining rows omitted")
          break
        end
        last = id
      end
    end

    def write(row, issue:)
      id = row["id"] if row.is_a?(Hash)
      if row.is_a?(Hash)
        row = row.merge("subject" => utf8_text(row["subject"]), "body" => utf8_text(row["body"]))
      end
      begin
        MailDraft.validate!(row)
      rescue Invalid
        return omitted(issue, id, "invalid private draft omitted")
      end
      return false unless available?(issue: issue, id: id, writing: true)
      member = row["member"]
      unless member_id?(member) && columns("users").include?("user_id")
        return omitted(issue, id, "destination private draft owner unavailable")
      end
      # New native rows may contain incomplete writing. They remain drafts
      # and will require completion and recipient selection in phpBB's UCP.
      subject, body = row.values_at("subject", "body")
      if modern? && body.match?(XML_CONTROLS)
        return omitted(issue, id, "private draft contains unsupported XML characters")
      end
      subject = escaped(subject)
      body = escaped(body)
      body = "<t>#{body}</t>" if modern?
      unless representable?("draft_subject", subject) && representable?("draft_message", body)
        return omitted(issue, id, "private draft cannot be represented in the native draft columns")
      end
      begin
        @db.require_transactional!(%w[drafts users])
      rescue Invalid
        return omitted(issue, id, "private draft storage is unavailable or nontransactional")
      end
      restriction = columns("users").include?("user_type") ? " AND user_type<>2" : ""
      owner = @db.query("SELECT user_id FROM {prefix}users WHERE user_id=#{member}#{restriction} FOR UPDATE").rows
      return omitted(issue, id, "destination private draft owner unavailable") unless owner == [[member]]

      draft = @db.insert("drafts", user_id: member, topic_id: 0, forum_id: 0, save_time: row.fetch("time"),
        draft_subject: subject, draft_message: body)
      raise Invalid, "Invalid destination private draft ID" unless MailDraft.id?(draft)
      # Only bind protected addresses to the exact newly stored text.
      # Compare here, before unescaping entities or stripping storage tags.
      stored = @db.query(<<~SQL).rows
        SELECT user_id,topic_id,forum_id,save_time,draft_subject,draft_message
        FROM {prefix}drafts WHERE draft_id=#{draft} LIMIT 2 FOR UPDATE
      SQL
      unless stored == [[member, 0, 0, row.fetch("time"), subject, body]]
        raise Invalid, "Destination private draft changed during write"
      end
      if row.fetch("to").any? || row.fetch("bcc").any? || row.key?("reply")
        issue.call("mail_draft", id, "phpBB cannot retain private draft To/BCC addresses or reply links; editable text retained")
      end
      draft
    end

    private

    def modern? = %w[phpbb32 phpbb33].include?(@engine)
    def member_id?(id) = MailDraft.id?(id) && id > 1

    def columns(table)
      @columns[table] ||= if @db.table_names.include?(table)
        @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='{prefix}#{table}'").rows.flatten
      else
        []
      end
    end

    def available?(issue:, id: nil, writing: false)
      if !@db.table_names.include?("drafts")
        issue.call("mail_draft", id, "native private draft storage unavailable") if writing
        return false
      end
      return true if (COLUMNS - columns("drafts")).empty?
      issue.call("mail_draft", id, "incomplete native private draft schema; draft omitted")
      false
    end

    def utf8_text(value)
      return unless value.is_a?(String)
      text = value.dup.force_encoding(Encoding::UTF_8)
      text if text.valid_encoding? && !text.include?("\0")
    end

    def decode_text(value)
      text = utf8_text(value)
      CGI.unescapeHTML(text) if text
    end

    def decode_body(value)
      value = utf8_text(value)
      return unless value
      if modern? && value.match?(/\A<[rt][ >]/)
        # s9e's stock Unparser removes storage tags and decodes entities.
        # It retains the author-entered [b], [/b], URLs and other text in
        # those tags. Require a single balanced native literal document,
        # and never resolve entities or execute markup from an offline DB.
        return if value.match?(XML_CONTROLS)
        text = unparse(value)
        return CGI.unescapeHTML(text) if text
        return
      end
      # 3.0/3.1 and some upgraded drafts retain the escaped editor input.
      # The legacy native unparser treats an actual <br /> as a line break.
      text = value.gsub("<br />", "\n")
      CGI.unescapeHTML(text) unless text.include?("<")
    end

    def unparse(value)
      scanner = StringScanner.new(value)
      stack = []
      text = +""
      root = nil
      until scanner.eos?
        if scanner.scan(XML_OPEN)
          name, closed = scanner[1], scanner[2] == "/"
          if stack.empty?
            return if root || !%w[r t].include?(name) || closed
            root = name
          end
          stack << name unless closed
          return if stack.size > 256
        elsif scanner.scan(XML_CLOSE)
          return if stack.empty? || stack.pop != scanner[1]
        elsif scanner.scan(/[^<]+/)
          return if stack.empty?
          text << scanner.matched
        else
          return
        end
      end
      text if root && stack.empty?
    end

    def escaped(value)
      # Native request text is HTML-escaped. Numeric references also keep
      # supplementary Unicode usable in phpBB's older UTF8MB3 storage.
      CGI.escapeHTML(value).gsub(/[^\u0000-\uFFFF]/) { |character| "&#%d;" % character.ord }
    end

    def representable?(column, text)
      length, charset, octets = @text_columns[column] ||= @db.query(<<~SQL).rows.first
        SELECT CHARACTER_MAXIMUM_LENGTH, CHARACTER_SET_NAME, CHARACTER_OCTET_LENGTH FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}drafts' AND column_name='#{column}'
      SQL
      return false unless length && octets && text.valid_encoding? && text.length <= length.to_i
      if %w[utf8mb4 utf8 utf8mb3].include?(charset)
        return text.bytesize <= octets.to_i
      end
      return false unless charset&.match?(/\A[a-zA-Z0-9_]+\z/)
      hex = text.unpack1("H*")
      converted, size = @db.query(<<~SQL).rows.first
        SELECT CONVERT(CONVERT(CONVERT(X'#{hex}' USING utf8mb4) USING #{charset}) USING utf8mb4),
          OCTET_LENGTH(CONVERT(CONVERT(X'#{hex}' USING utf8mb4) USING #{charset}))
      SQL
      converted == text && size.to_i <= octets.to_i
    end

    def omitted(issue, id, reason)
      issue.call("mail_draft", id, reason)
      false
    end
  end
end
