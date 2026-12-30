require_relative "native_draft_identity"
require_relative "protected_draft"

module BoardMove
  # The native draft remains the only copy of the writing. History stores the
  # intended audience and a fingerprint of the exact native row. A missing
  # or changed row must never create a new draft or attach stale addresses.
  class PhpbbDraftAddresses
    RETENTION = 180 * 86_400

    def initialize(db, engine, drafts, issue:)
      @db, @engine, @drafts, @issue = db, engine, drafts, issue
      @identity = NativeDraftIdentity.new(db, engine)
      @pending = Hash.new { |hash, id| hash[id] = [] }
      @restore_addresses = BoardMove.preserve_drafts?
      @now = Time.now.to_i
    end

    def capture_reply(mail, id) = @identity.capture_reply(mail, id)

    def save(mapped, history)
      raise Invalid, "Prepare history before preserving draft addresses" unless history&.prepared?
      signature = @identity.audience(mapped)
      raise Invalid, "Missing private draft participant" unless signature
      native = mapped.except("reply", "reply_type").merge("to" => [], "bcc" => [])
      id = @drafts.write(native, issue: @issue)
      return unless id

      expires = mapped.fetch("imported_until") { mapped.fetch("time") + RETENTION }
      fields = mapped.except("subject", "body", "reply_type").merge(
        "type" => "mail_draft", "id" => id, "native_draft_digest" => stored_digest(id),
        "imported_until" => expires)
      reply_signature = @identity.reply(fields["reply"])
      if fields["reply"] && !reply_signature
        fields.delete("reply")
        report(mapped, "Original incoming letter could not be verified. Draft reply link omitted")
      end
      history.save_draft(row: fields, member: fields.fetch("member"), signature: signature,
        reply_signature: reply_signature, expires: expires)
      report(mapped, "phpBB keeps the writing. Draft addresses and expiry are available only on protected return")
      mapped.fetch("member")
    end

    def watch_replies(history, members)
      history&.each_draft("mail_draft") do |head, fields, bytes|
        unless bytes.nil? && head.fetch("engine") == @engine && fields.key?("native_draft_digest")
          raise Invalid, "Mismatched phpBB draft metadata"
        end
        id = fields.fetch("id")
        if @restore_addresses
          @pending[id] << [fields, head.fetch("data")]
          if fields["reply"] && members.include?(fields["member"]) && fields["imported_until"] > @now
            yield fields.values_at("member", "reply")
          end
        else
          @pending[id] << [fields.slice("native_draft_digest", "imported_until"), nil]
        end
      end
    end

    def export(package, members, _history, &reply)
      @drafts.read(members: members, issue: @issue) do |row|
        records = @pending.delete(row.fetch("id"))
        if records && !recover(row, records, members, &reply)
          report(row, "Expired or future private draft omitted")
          next
        end
        package.add("mail_draft", **MailDraft.validate!(row))
      end
      @pending.each_key { |id| @issue.call("mail_draft", id, "Native draft unavailable. Older addresses withheld") }
    end

    private

    # The digest binds the owner ID, save time and exact writing. Enforce
    # the earliest matching cutoff even when addresses cannot be restored.
    def recover(row, records, members, &reply)
      digest = stored_digest(row.fetch("id"))
      cutoff = records.filter_map do |fields, _|
        fields.fetch("imported_until") if fields["native_draft_digest"] == digest
      end.min
      unless cutoff
        report(row, "Native draft changed. Older addresses withheld")
        return true
      end
      return false if cutoff <= @now || row["time"] > @now

      row["imported_until"] = cutoff
      if records.size > 1
        report(row, "Ambiguous private draft. Older addresses withheld")
      elsif !@restore_addresses
        report(row, "Kept draft deadline only. Review PRESERVE_DRAFTS to recover addresses")
      else
        fields, evidence = records.first
        restore(row, fields, evidence, members, &reply)
      end
      true
    end

    def restore(row, fields, evidence, members)
      unless row.values_at("member", "time") == fields.values_at("member", "time") &&
          @identity.participants(fields).all? { |id| members.include?(id) } &&
          @identity.audience(fields) == evidence.fetch("signature")
        return report(row, "Participant changed. Kept draft deadline without older addresses")
      end

      row.merge!(fields.slice("to", "bcc"))
      return unless fields["reply"]
      link = yield fields.values_at("member", "reply")
      if link && evidence["reply_signature"] && @identity.reply(fields["reply"]) == evidence["reply_signature"]
        row["reply_type"], row["reply"] = link
      else
        report(row, "The original incoming letter changed or disappeared. Draft reply link omitted")
      end
    end

    # Compare stored bytes, even when two different entity encodings or
    # formatter documents would produce the same editor text.
    def stored_digest(id)
      rows = @db.query(<<~SQL).rows
        SELECT user_id,save_time,SHA2(BINARY draft_subject,256),SHA2(BINARY draft_message,256)
        FROM {prefix}drafts WHERE draft_id=#{Integer(id)} AND topic_id=0 AND forum_id=0 LIMIT 2
      SQL
      raise Invalid, "Cannot verify the native private draft" unless rows.one? && rows.first.none?(&:nil?)
      Digest::SHA256.hexdigest(JSON.generate([@engine, id, *rows.first]))
    end

    def report(row, reason) = @issue.call("mail_draft", row.fetch("id"), reason)
  end
end
