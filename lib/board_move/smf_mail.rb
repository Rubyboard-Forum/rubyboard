require "cgi"
require_relative "smf_mail_labels"

module BoardMove
  # SMF keeps one message body and one delivery row per recipient. Deletion
  # of the sender's copy and deletion of each recipient's copy are independent.
  class SmfMail
    attr_reader :current_head

    def initialize(db, engine)
      raise Invalid, "Unsupported SMF mail profile" unless %w[smf20 smf21].include?(engine)
      @db, @engine = db, engine
      @labels = SmfMailLabels.new(db, engine)
    end

    def read(members:, decode:, plain:, issue:, only_ids: nil)
      if only_ids && (!only_ids.is_a?(Array) || only_ids.empty? || only_ids.size > MailItem::MAX_RECIPIENTS + 1 || !only_ids.all? { |id| MailItem.id?(id) })
        raise Invalid, "Invalid native mail selection"
      end
      after = 0
      original_name = historical_name_column? ? <<~SQL : "''"
        CASE WHEN EXISTS (
          SELECT 1 FROM {prefix}members m WHERE m.id_member=pm.id_member_from
            AND BINARY m.member_name=BINARY pm.from_name
        ) THEN '' ELSE pm.from_name END
      SQL
      loop do
        messages = @db.query(<<~SQL).rows
          SELECT id_pm,id_member_from,deleted_by_sender,msgtime,body,subject,id_pm_head,#{original_name}
          FROM {prefix}personal_messages pm WHERE id_pm>#{after} #{"AND id_pm IN (#{only_ids.join(',')})" if only_ids} ORDER BY id_pm LIMIT 250
        SQL
        break if messages.empty?

        ids = messages.map(&:first).join(",")
        folder_column = @engine == "smf20" ? "r.labels" : "r.in_inbox"
        deliveries = @db.query(<<~SQL).rows.group_by(&:first)
          SELECT r.id_pm,r.id_member,r.bcc,r.deleted,r.is_read,#{folder_column}
          FROM {prefix}pm_recipients r WHERE r.id_pm IN (#{ids}) ORDER BY r.id_pm,r.id_member
        SQL
        @labels.prepare_read(ids, deliveries)
        messages.each do |id, sender, deleted, time, body, subject, head, from_name|
          recipients = deliveries.fetch(id, [])
          unless valid_retention?(sender, deleted, recipients, members)
            issue.call("message", id, "missing account, recipient, or invalid retention flags; envelope omitted")
            next
          end
          if deleted == 1 && recipients.all? { |_, _, _, removed, *| removed == 1 }
            issue.call("message", id, "all copies deleted")
            next
          end
          unless body.is_a?(String) && body.valid_encoding? && time.is_a?(Integer) && time.between?(0, 4_294_967_295)
            issue.call("message", id, "invalid body or timestamp; envelope omitted")
            next
          end
          text = plain.call(body, "")
          if text.strip.empty? || text.include?("\0")
            issue.call("message", id, "empty or invalid body; envelope omitted")
            next
          end

          @current_head = head
          row = { "id" => id, "sender" => sender, "sent" => deleted.zero?, "time" => time, "body" => text,
            "recipients" => recipients.map do |_, recipient, blind, removed, read, folder|
              kept = removed.zero?
              copy = { "member" => recipient, "blind" => blind == 1, "kept" => kept, "read" => kept && (read & 1) == 1 }
              if kept
                copy["replied"] = true if (read & 2) != 0
                @labels.read(copy, id, folder, decode: decode, issue: issue)
              end
              copy
            end }
          if subject.is_a?(String) && subject.valid_encoding?
            row["subject"] = decode.call(subject)
          elsif !subject.nil?
            issue.call("message_subject", id, "invalid subject omitted")
          end
          MailDetails.capture!(row, @engine, { "from_name" => from_name }, issue: issue) unless from_name == ""
          yield row
        end
        after = messages.last.first
      end
    end

    # Native IDs are mapped and subject is escaped by the caller. Store the
    # recipient tombstones even for sent-only copies, to retain their headers.
    # Never use the live sendpm routine: it would notify recipients or run rules.
    def write(row, subject:, issue:, archive: nil)
      body = CGI.escapeHTML(row.fetch("body")).gsub("[", "&#91;").gsub("]", "&#93;").gsub("\n", "<br>")
      unless body_fits?(body)
        return false if archive&.call(:body)
        issue.call("message", row.fetch("id"), "body cannot be represented in native mail storage; envelope omitted")
        return false
      end
      sender = row.fetch("sender")
      name = @db.query("SELECT member_name FROM {prefix}members WHERE id_member=#{Integer(sender)}").rows.dig(0, 0)
      unless name.is_a?(String)
        issue.call("message", row.fetch("id"), "sender missing from native accounts; envelope omitted")
        return false
      end
      @labels.prepare_write(row)
      if row.fetch("sent") && row["sent_labels"]&.any?
        issue.call("message_metadata", row.fetch("id"), "native sent labels unsupported; omitted")
      end
      id = @db.insert("personal_messages", id_member_from: sender, deleted_by_sender: row.fetch("sent") ? 0 : 1,
        from_name: name, msgtime: row.fetch("time"), subject: subject, body: body)
      @db.update("personal_messages", "id_pm", id, id_pm_head: id)
      recipients = row.fetch("recipients")
      recipients.each do |recipient|
        kept = recipient.fetch("kept")
        if kept && (recipient["forwarded"] || recipient["forwarded_message"])
          issue.call("message_metadata", row.fetch("id"), "native forwarded status unsupported; omitted")
        end
        fields, links = @labels.write(recipient, row.fetch("id"), multiple: recipients.size > 1, issue: issue)
        read = kept && recipient.fetch("read") ? 1 : 0
        read |= 2 if kept && recipient["replied"]
        @db.insert("pm_recipients", id_pm: id, id_member: recipient.fetch("member"), bcc: recipient.fetch("blind") ? 1 : 0,
          deleted: kept ? 0 : 1, is_read: read, is_new: 0, **fields)
        @labels.attach(id, links)
      end
      yield id if block_given?
      true
    end

    private

    # The native writer copies member_name verbatim. Compare bytes in
    # the same query so a changed spelling survives case-folding collations.
    def historical_name_column?
      return @historical_name_column if defined?(@historical_name_column)
      @historical_name_column = @db.query(<<~SQL).rows.size == 3
        SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND (
          (table_name='{prefix}personal_messages' AND column_name='from_name') OR
          (table_name='{prefix}members' AND column_name IN ('id_member','member_name')))
      SQL
    end

    def valid_retention?(sender, deleted, recipients, members)
      members.include?(sender) && sender.positive? && [0, 1].include?(deleted) && recipients.any? &&
        recipients.map { |_, member, *| member }.uniq.size == recipients.size &&
        recipients.all? do |_, member, blind, removed, read, _|
          member.positive? && members.include?(member) && [0, 1].include?(blind) && [0, 1].include?(removed) &&
            [0, 1, 2, 3].include?(read)
        end
    end

    def body_fits?(text)
      @body_charset ||= @db.query(<<~SQL).rows.dig(0, 0)
        SELECT CHARACTER_SET_NAME FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}personal_messages' AND column_name='body'
      SQL
      case @body_charset
      when "utf8mb4"
        text.bytesize <= 65_535
      when "utf8", "utf8mb3"
        text.bytesize <= 65_535 && text.codepoints.all? { |point| point <= 0xffff }
      else
        return false unless @body_charset&.match?(/\A[a-zA-Z0-9_]+\z/)
        converted = "CONVERT(CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) USING #{@body_charset})"
        decoded, length = @db.query("SELECT CONVERT(#{converted} USING utf8mb4),OCTET_LENGTH(#{converted})").rows.first
        decoded == text && length <= 65_535
      end
    end
  end
end
