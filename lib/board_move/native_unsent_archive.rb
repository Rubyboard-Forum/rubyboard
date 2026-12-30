require_relative "mail_draft"
require_relative "native_draft_identity"

module BoardMove
  # SMF 2.0 has no unsent mailbox. Keep the draft in sealed history only.
  # The writer and every intended address must still identify the same
  # accounts on return. A lost reply target only costs the optional link.
  class NativeUnsentArchive
    RETAINED = "No native private draft storage. Kept in encrypted history for private return only"
    CHANGED = "Private draft omitted because a participant changed or was excluded"
    EXPIRED = "Expired or future private draft omitted"
    UNLINKED = "No matching native reply link to a retained incoming copy"
    RETENTION = 180 * 86_400

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported private draft archive" unless engine == "smf20"
      @engine, @issue = engine, issue
      @identity = NativeDraftIdentity.new(db, engine)
      @now = Time.now.to_i
    end

    def watch_replies(history, members)
      history&.each_draft("mail_draft") do |head, row, _|
        next unless row["reply"] && members.include?(row["member"]) && head.fetch("expires") > @now
        yield row.values_at("member", "reply")
      end
    end

    def capture_reply(mail, id) = @identity.capture_reply(mail, id)

    def save(mapped, history)
      raise Invalid, "Prepare protected history before preserving private drafts" unless history&.prepared?
      expires = mapped.fetch("imported_until") { mapped.fetch("time") + RETENTION }
      row = mapped.merge("imported_until" => expires)
      MailDraft.validate!(row)
      signature = @identity.audience(row)
      return report(row, CHANGED) unless signature
      reply_signature = @identity.reply(row["reply"])
      remove_link(row) if row["reply"] && !reply_signature
      history.save_draft(row: row, member: row.fetch("member"), signature: signature,
        reply_signature: reply_signature, expires: expires)
      report(row, RETAINED)
      row["member"]
    end

    def export(package, members, history)
      number = 0
      history&.each_draft("mail_draft") do |head, row, bytes|
        MailDraft.validate!(row)
        expires = head.fetch("expires")
        unless bytes.nil? && row["type"] == "mail_draft" && !row.key?("reply_type") &&
            head.values_at("engine", "id", "member") == [@engine, row["id"], row["member"]] &&
            row["imported_until"] == expires && expires > row["time"] && expires <= @now + RETENTION
          raise Invalid, "Mismatched protected private draft"
        end
        next report(row, EXPIRED) if expires <= @now || row["time"] > @now
        saved = head.fetch("data")
        unless @identity.participants(row).all? { |id| members.include?(id) } && saved["signature"] && @identity.audience(row) == saved["signature"]
          next report(row, CHANGED)
        end

        # A board can hold several imports with overlapping original IDs.
        number += 1
        copy = row.except("type").merge("id" => number)
        if row["reply"]
          link = yield row.values_at("member", "reply")
          if link && saved["reply_signature"] && @identity.reply(row["reply"]) == saved["reply_signature"]
            copy["reply_type"], copy["reply"] = link
          else
            remove_link(copy)
          end
        end
        package.add("mail_draft", **MailDraft.validate!(copy))
      end
    end

    private

    def remove_link(row)
      row.delete("reply")
      report(row, UNLINKED)
    end

    def report(row, reason)
      @issue.call("mail_draft", row.fetch("id"), reason)
      nil
    end
  end
end
