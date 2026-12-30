require "set"
require_relative "../message_subject"
require_relative "mail_item"
require_relative "native_member_fingerprints"

module BoardMove
  # Only an adapter's explicit, pre-insert capability refusal reaches save.
  # An invalid header, a failed access check or a partial write is never
  # grounds for making a new private copy.
  class NativeUndeliverableMail
    KIND = "undeliverable_mail"
    REASONS = {
      body: "Native message text limit or encoding",
      blind: "MyBB requires a visible To address",
      addresses: "MyBB address storage limit",
      self_copy: "Ambiguous phpBB self-delivery"
    }.freeze
    CHANGED = "Protected letter omitted because a participant changed or was excluded"
    EXPIRED = "Protected letter expired. Run prune-history on the stopped copy"

    def initialize(db, engine, issue:, preserve: ENV.fetch("PRESERVE_UNDELIVERABLE_MAIL", "no"))
      unless %w[yes no].include?(preserve)
        raise Invalid, "Use PRESERVE_UNDELIVERABLE_MAIL=yes or no"
      end
      @enabled = preserve == "yes"
      @engine, @issue = engine, issue
      @people = NativeMemberFingerprints.new(db, engine)
    end

    def enabled? = @enabled

    def save(row, mapped, reason:, expires:, history:, files:, archive:)
      return false unless enabled?
      raise Invalid, "Prepare protected history before keeping undeliverable mail" unless history.prepared?
      id = mapped.fetch("id")
      if files && !archive.enabled?
        return omit(id, "Letter with private files left in package. Also enable PRESERVE_MAIL_FILES for protected return")
      end
      now = Time.now.to_i
      unless expires.is_a?(Integer) && expires <= now + 180 * 86_400 && mapped.fetch("imported_until", expires) == expires
        raise Invalid, "Invalid undeliverable letter deadline"
      end
      return omit(id, EXPIRED) if expires <= now
      # Keep direct messages in their own ID namespace. Only mail_item
      # envelopes can be the parent of a protected file.
      mail = if row.fetch("type") == "message"
        raise Invalid, "Invalid direct message mapping" unless MailItem.direct?(mapped) && !files
        row.merge("sender" => mapped.fetch("sender"), "recipient" => mapped.fetch("recipients").first.fetch("member"))
      else
        mapped
      end
      mail = mail.merge("imported_until" => expires)
      begin
        ids = self.class.participants(mail)
      rescue Invalid
        return omit(id, "Invalid private letter omitted from protected history")
      end
      return omit(id, "Future private letter metadata omitted") if mail["time"] > now || mail["read_at"].to_i > now
      if JSON.generate(JSON.generate(mail)).bytesize > 580 * 1024
        return omit(id, "Letter exceeds the protected archive limit. Keep the private package")
      end
      signature = identity(ids)
      return omit(id, CHANGED) unless signature

      history.save_undeliverable_mail(mail, signature: signature)
      archive.undeliverable(mail, origin: history.mail_origin, expires: expires) if files
      @issue.call(mail.fetch("type"), id, "#{REASONS.fetch(reason)}. Kept in encrypted history for private return only")
      true
    end

    def export(package, saved:, members:, after:)
      seen = Set.new
      saved.each do |row|
        id = row.fetch("id")
        unless row["engine"] == @engine && seen.add?(row.values_at("origin", "table", "id"))
          raise Invalid, "Conflicting protected private mail"
        end
        if HistoryRecord.expired?(row)
          omit(id, EXPIRED)
          next
        end
        unless enabled?
          omit(id, "Letter remains in protected history. Review PRESERVE_UNDELIVERABLE_MAIL before returning")
          next
        end
        mail = self.class.unpack(row)
        ids = self.class.participants(mail)
        unless ids.all? { |member| members.include?(member) } && identity(ids) == row.dig("data", "participants")
          omit(id, CHANGED)
          next
        end
        after += 1
        raise Invalid, "No available private message ID" unless MailItem.id?(after)
        package.add(mail.fetch("type"), **mail.except("type").merge("id" => after))
        yield row, after if block_given?
      end
    end

    def self.unpack(row)
      data = row.fetch("data")
      unless row["kind"] == KIND && ENGINES.include?(row["engine"]) &&
          row["original"] == { "member" => row["member"] } && data.keys.sort == %w[original participants] &&
          data["participants"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(data["participants"]) &&
          data["original"].is_a?(String)
        raise Invalid, "Invalid undeliverable letter"
      end
      mail = JSON.parse(data["original"], max_nesting: 6, allow_duplicate_key: false)
      participants(mail)
      unless mail.values_at("type", "sender", "id", "time", "imported_until") ==
          row.values_at("table", "member", "id", "time", "expires")
        raise Invalid, "Mismatched undeliverable letter"
      end
      mail
    rescue JSON::ParserError
      raise Invalid, "Unreadable undeliverable letter"
    end

    # Check every historical participant, even a deleted copy or blind
    # address. The stored retention bits, never the address list, grant access.
    def self.participants(mail)
      unless mail.is_a?(Hash) && %w[mail_item message].include?(mail["type"]) && !mail.key?("groups") &&
          MessageSubject.valid?(mail["subject"])
        raise Invalid, "Invalid undeliverable mail header"
      end
      envelope = MailItem.validate!(MailItem.expand(mail))
      unless mail["imported_until"].is_a?(Integer) && mail["imported_until"].between?(mail["time"] + 1, 4_294_967_295) &&
          !mail["body"].delete("\r\n\t").match?(/[[:cntrl:]]/)
        raise Invalid, "Invalid undeliverable mail content"
      end
      if mail["type"] == "message"
        stamp = mail["read_at"]
        unless MailItem.direct?(envelope) && (stamp.nil? ||
            (mail["read"] && stamp.is_a?(Integer) && stamp.between?(mail["time"], mail["imported_until"])))
          raise Invalid, "Invalid undeliverable direct message"
        end
      end
      envelope.fetch("recipients").map { |copy| copy.fetch("member") }.push(mail.fetch("sender")).uniq.sort
    end

    private

    def omit(id, reason)
      @issue.call("mail_item", id, reason)
      false
    end

    def identity(ids)
      records = @people.fetch(ids)
      return unless records.size == ids.length
      Digest::SHA256.hexdigest(JSON.generate(ids.map { |member| [member, records.fetch(member)] }))
    end
  end
end
