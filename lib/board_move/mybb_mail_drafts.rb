require_relative "mail_draft"
require_relative "mybb_mail"

module BoardMove
  # MyBB stores a draft in the writer's folder 3. It has no delivered copies.
  # Reuse the mail adapter's bounded ID parser and native column checks, but
  # keep unfinished text and the two editable address lists intact.
  class MybbMailDrafts < MybbMail
    UINT_MAX = 4_294_967_295

    def read(members:, issue:)
      reply_fields = reply_column? ? "d.deletetime,p.pmid" : "0,NULL"
      if reply_column?
        join = "LEFT JOIN {prefix}privatemessages p ON p.pmid=d.deletetime AND p.uid=d.uid AND p.folder NOT IN (3,4)"
      end
      cursor = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT d.pmid,d.uid,d.fromid,d.toid,d.dateline,d.subject,d.message,d.recipients,#{reply_fields}
          FROM {prefix}privatemessages d
          #{join}
          WHERE d.folder=3 AND d.pmid>#{cursor} ORDER BY d.pmid LIMIT 100
        SQL
        rows.each do |values|
          row = read_draft(values, members, issue)
          yield row if row
        end
        break if rows.size < 100
        cursor = Integer(rows.last.first)
      end
    end

    def write(row, issue:)
      MailDraft.validate!(row)
      id, owner, to, bcc, subject, body = row.fetch_values("id", "member", "to", "bcc", "subject", "body")
      unless [owner, *to, *bcc].all? { |uid| uid <= UINT_MAX }
        return skip(issue, id, "account exceeds MyBB's identifier range")
      end
      # MyBB's PM editor enforces 85 characters even on installations with a
      # wider SQL subject column. Do not truncate a member's editable text.
      unless subject.match?(/[^[:space:]]/) && body.match?(/[^[:space:]]/) && subject.length <= 85 &&
          !subject.match?(/[[:cntrl:]]/) && fits_text?("subject", subject) && fits_text?("message", body)
        return skip(issue, id, "draft exceeds MyBB editor or character set limits")
      end
      addresses = to.empty? && bcc.empty? ? "a:0:{}" : AddressList.dump(to, bcc)
      unless fits_text?("recipients", addresses)
        return skip(issue, id, "draft exceeds MyBB address storage limits")
      end
      reply = row["reply"]
      if reply && !available_reply?(owner, reply)
        issue.call("mail_draft", id, "unavailable MyBB reply link omitted")
        reply = nil
      end
      # A nonzero toid would override the To list in private.php. On draft
      # rows only, deletetime is the original PM id for a pending reply.
      fields = { uid: owner, fromid: owner, toid: 0, folder: 3, status: 0, recipients: addresses,
        subject: subject, message: body, dateline: row.fetch("time"), receipt: 0, includesig: 0, smilieoff: 1 }
      fields[:deletetime] = reply || 0 if reply_column?
      native_id = @db.insert("privatemessages", fields)
      yield native_id, nil if block_given?
      true
    end

    private

    def reply_column?
      return @reply_column if defined?(@reply_column)

      @reply_column = @db.query(<<~SQL).rows.any?
        SELECT 1 FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}privatemessages' AND column_name='deletetime'
      SQL
    end

    def available_reply?(owner, reply)
      return false unless reply_column?

      @db.query(<<~SQL).rows.any?
        SELECT 1 FROM {prefix}privatemessages
        WHERE pmid=#{reply} AND uid=#{owner} AND folder NOT IN (3,4)
      SQL
    end

    def read_draft(values, members, issue)
      id, owner, sender, toid, time, subject, body, raw, original, reply = values
      return skip(issue, id, "missing or inconsistent MyBB draft owner") unless owner == sender && members.include?(owner)
      addresses = draft_addresses(raw, toid)
      return skip(issue, id, "ambiguous MyBB draft addresses") unless addresses

      to, bcc = addresses
      row = { "id" => id, "member" => owner, "time" => time, "subject" => subject, "body" => body,
        "to" => to, "bcc" => bcc }
      row["reply"] = reply if reply
      MailDraft.validate!(row)
      if (to + bcc).any? { |uid| !members.include?(uid) }
        to.select! { |uid| members.include?(uid) }
        bcc.select! { |uid| members.include?(uid) }
        issue.call("mail_draft", id, "unavailable MyBB draft addresses omitted")
      end
      issue.call("mail_draft", id, "unavailable MyBB reply link omitted") if original != 0 && !reply
      row
    rescue Invalid
      skip(issue, id, "invalid MyBB draft")
    end

    # Unlike a sent message, a draft may have no recipients or only BCCs.
    # Accept only MyBB's literal to/bcc keys with bounded numeric lists.
    def draft_addresses(raw, toid)
      return unless raw.is_a?(String) && raw.ascii_only? && raw.bytesize <= MAX_NATIVE_BYTES
      scanner = StringScanner.new(raw)
      addresses = {}
      unless raw.empty?
        return unless scanner.scan(/a:([012]):\{/)
        scanner[1].to_i.times do
          return unless scanner.scan(/s:(2|3):"(to|bcc)";/)
          key = scanner[2]
          return if key.bytesize != scanner[1].to_i || addresses.key?(key)
          ids = AddressList.array(scanner)
          return unless ids
          addresses[key] = ids
        end
        return unless scanner.scan(/\}/) && scanner.eos?
      end
      to = addresses.fetch("to", [])
      if toid != 0
        return unless to.empty? || to == [toid]
        to = [toid]
      end
      [to, addresses.fetch("bcc", [])]
    end

    def skip(issue, id, reason)
      issue.call("mail_draft", id, "#{reason}; draft omitted")
      false
    end
  end
end
