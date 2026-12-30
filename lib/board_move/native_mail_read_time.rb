require_relative "native_mail_copy_metadata"

module BoardMove
  # Read flags do not tell us when someone opened a letter. Preserve a
  # known date separately from the durable expiry record so that pruning
  # can remove the date without extending the original deadline.
  class NativeMailReadTime
    KIND = "mail_read_time".freeze
    TABLE = "mail_read_times".freeze

    def self.unpack(row)
      binding, entries = NativeMailCopyMetadata.unpack(row, kind: KIND, table: TABLE)
      recipients = binding.fetch("recipients").to_h
      seen = Set.new
      entries.each do |entry|
        unless entry.is_a?(Hash) && entry.keys.sort == %w[member read_at role] && entry["role"] == "received" &&
            HistoryRecord.id?(entry["member"]) && seen.add?(entry["member"]) &&
            (recipients.fetch(entry["member"], 0) & NativeMailIdentity::KEPT) != 0 &&
            entry["read_at"].is_a?(Integer) && entry["read_at"].between?(row["time"], row["expires"] - 1)
          raise Invalid, "Invalid protected recipient read time"
        end
      end
      [binding, entries]
    end

    def initialize(db, engine)
      @archive = NativeMailCopyMetadata.new(db, engine, self.class)
    end

    def save(mail, ids:, expires:, issue:, store:)
      known = mail.fetch("recipients").select { |copy| copy["read_at"] }
      return [] if known.empty? || !store
      binding, actual = @archive.observed(mail, ids: ids) { nil }
      retained = actual ? actual.fetch("recipients").to_h { |copy| [copy["member"], copy] } : {}
      entries = []
      decisions = known.map do |copy|
        member = copy.fetch("member")
        current = retained[member]
        if current && current["kept"] && current["read"] && current["read_at"] == copy["read_at"]
          "native"
        elsif current && current["kept"] && current["read"] && !current["read_at"]
          entries << { "role" => "received", "member" => member, "read_at" => copy["read_at"] }
          "protected"
        else
          issue.call(KIND, mail["id"], "Could not verify the recipient's read time on the native copy")
          "unverified"
        end
      end
      if entries.any?
        @archive.append(binding, entries, expires: expires, store: store)
        issue.call(KIND, mail["id"], "Original read times retained in expiring protected history")
      end
      decisions
    end

    def register(row, sequence) = @archive.register(row, sequence)
    def unresolved = @archive.unresolved

    def recover(reader, mail, ids:, issue:, cutoff:)
      candidates = @archive.candidates(mail, ids: ids, cutoff: cutoff) { |sequence| reader.mail_read_time(sequence) }
      return unless candidates
      if candidates.empty?
        issue.call(KIND, mail["id"], "Earlier read times could not be verified against native mail")
        return
      end
      mail.fetch("recipients").each do |copy|
        key = ["received", copy.fetch("member")]
        next unless candidates.key?(key) && copy["kept"] && copy["read"] && !copy["read_at"]
        stamp = candidates[key]&.fetch("read_at")
        if stamp && stamp <= Time.now.to_i && (!cutoff || stamp < cutoff)
          copy["read_at"] = stamp
        else
          issue.call(KIND, mail["id"], "Conflicting or out-of-range original read time omitted")
        end
      end
    end
  end
end
