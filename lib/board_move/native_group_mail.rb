require "set"
require_relative "history_record"
require_relative "group_mail_record"
require_relative "native_member_fingerprints"

module BoardMove
  # The destination has no faithful representation for these envelopes.
  # Never manufacture recipient rows or alter mailbox totals. Reading the
  # protected copy on a later move also requires explicit operator opt-in.
  class NativeGroupMail
    MAX_BYTES = 580 * 1024
    RETAINED = "Group addressing unavailable on destination. Kept in encrypted history for private return only"
    OMITTED = "group addressing unavailable on destination, retained in private package"
    CHANGED = "Group letter omitted because a participant changed or was excluded"
    EXPIRED = "Protected group letter expired. Run prune-history on the stopped copy"

    def initialize(db, engine, issue:, preserve: ENV.fetch("PRESERVE_GROUP_MAIL", "no"))
      raise Invalid, "Use PRESERVE_GROUP_MAIL=yes or no" unless %w[yes no].include?(preserve)
      @enabled = preserve == "yes"
      @engine, @issue = engine, issue
      @fingerprints = NativeMemberFingerprints.new(db, engine)
      @names = {}
    end

    attr_reader :names
    def enabled? = @enabled

    def remember(row)
      return unless enabled?
      id = row.fetch("id")
      raise Invalid, "Repeated historical group ID" if @names.key?(id)
      @names[id] = row.fetch("name")
    end

    def self.record(mail, engine:, origin:, signature:)
      row = { "kind" => "group_mail", "table" => "group_mail", "id" => mail.fetch("id"),
        "member" => mail.fetch("sender"), "time" => mail.fetch("time"), "expires" => mail.fetch("imported_until"),
        "data" => { "participants" => signature, "original" => JSON.generate(mail) } }
      HistoryRecord.build(row, engine: engine, origin: origin)
    end

    def save(mapped, history:, names:, expires:, files:)
      id = mapped.fetch("id")
      return report(id, OMITTED) unless enabled?
      return report(id, "#{OMITTED} with its files") if files
      raise Invalid, "Prepare protected history before preserving group mail" unless history.prepared?
      now = Time.now.to_i
      unless expires.is_a?(Integer) && expires <= now + 180 * 86_400
        raise Invalid, "Invalid protected mail deadline"
      end
      return report(id, EXPIRED) if expires <= now
      if mapped.fetch("groups").any? { |group| !group["retired"] && !names.key?(group["id"]) }
        return report(id, "#{OMITTED} due to a missing original group")
      end
      begin
        mail = GroupMailRecord.build(mapped, names: names, expires: expires)
      rescue Invalid
        return report(id, "#{OMITTED} due to an invalid header or date")
      end
      if JSON.generate(JSON.generate(mail)).bytesize > MAX_BYTES
        return report(id, "#{OMITTED} because it exceeds the protected archive limit")
      end
      signature = identity(GroupMailRecord.participants(mail))
      return report(id, CHANGED) unless signature

      history.save_group_mail(mail, signature: signature)
      @issue.call("mail_item", id, RETAINED)
      true
    end

    def export(package, saved:, members:, after:)
      seen = Set.new
      saved.each do |row|
        id = row.fetch("id")
        unless row["kind"] == "group_mail" && row["engine"] == @engine && seen.add?([row.fetch("origin"), id])
          raise Invalid, "Conflicting protected group mail"
        end
        if HistoryRecord.expired?(row)
          report(id, EXPIRED)
          next
        end
        unless enabled?
          report(id, "Private group letter remains in protected history. Review PRESERVE_GROUP_MAIL before returning")
          next
        end
        mail = HistoryRecord.group_mail!(row)
        ids = GroupMailRecord.participants(mail)
        unless ids.all? { |member| members.include?(member) } && identity(ids) == row.dig("data", "participants")
          report(id, CHANGED)
          next
        end
        # The source ID belongs to an earlier board. Never let a native
        # attachment or reply target bind to the recovered message.
        after += 1
        raise Invalid, "No available private message ID" unless MailItem.id?(after)
        package.add("mail_item", **mail.except("type").merge("id" => after))
        yield row, after if block_given?
      end
    end

    private

    def report(id, reason)
      @issue.call("mail_item", id, reason)
      false
    end

    def identity(ids)
      records = @fingerprints.fetch(ids)
      return unless records.size == ids.length
      Digest::SHA256.hexdigest(JSON.generate(ids.map { |member| [member, records.fetch(member)] }))
    end
  end
end
