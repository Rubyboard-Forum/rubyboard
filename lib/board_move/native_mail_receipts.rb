require_relative "native_mail_copy_metadata"

module BoardMove
  # MyBB receipt=1 is an outstanding request which allows the sender to
  # cancel an unread delivery. Never recreate that native action. Only a
  # completed receipt can be restored on a retained, already-read copy.
  class NativeMailReceipts
    KIND = "mail_receipt".freeze
    TABLE = "mail_receipts".freeze
    VALUES = [1, 2].freeze

    def self.requested?(mail)
      mail.fetch("recipients").any? { |copy| copy["kept"] && VALUES.include?(copy.dig("state", "receipt")) }
    end

    def self.unpack(row)
      binding, entries = NativeMailCopyMetadata.unpack(row, kind: KIND, table: TABLE)
      retained = binding.fetch("recipients").to_h
      seen = Set.new
      entries.each do |entry|
        unless entry.is_a?(Hash) && entry.keys.sort == %w[baseline member receipt role] && entry["role"] == "received" &&
            HistoryRecord.id?(entry["member"]) && seen.add?(entry["member"]) &&
            (retained.fetch(entry["member"], 0) & NativeMailIdentity::KEPT) != 0 && entry["receipt"].is_a?(Integer) && VALUES.include?(entry["receipt"]) &&
            entry["baseline"].is_a?(String) && /\A[a-f0-9]{64}\z/.match?(entry["baseline"])
          raise Invalid, "Invalid protected MyBB receipt entry"
        end
      end
      [binding, entries]
    end

    def initialize(db, engine)
      @db, @engine = db, engine
      @archive = NativeMailCopyMetadata.new(db, engine, self.class)
    end

    def save(mail, ids:, expires:, issue:, store:)
      return [] unless store && self.class.requested?(mail)
      wanted = mail.fetch("recipients").select { |copy| copy["kept"] && VALUES.include?(copy.dig("state", "receipt")) }
      binding, actual, snapshots = @archive.observed(mail, ids: ids) { |row, native_ids, adapter| observed(row, native_ids, adapter) }
      unless actual
        issue.call(KIND, mail["id"], "Native receipt identity could not be verified for protected return")
        return ["unverified"]
      end
      visible = actual.fetch("recipients").select { |copy| copy["kept"] }.to_h { |copy| [copy["member"], copy] }
      entries = []
      decisions = wanted.map do |copy|
        member = copy.fetch("member")
        value = copy.dig("state", "receipt")
        native = snapshots[member]
        current = visible[member]
        if !native || !current
          issue.call(KIND, mail["id"], "Receipt belongs to an excluded or unverifiable native copy")
          next "unverified"
        end
        if mybb? && native["native_receipt"] && native["native_receipt"] != 0
          raise Invalid, "Unexpected receipt on a newly written native letter"
        end
        restored = BoardMove.restore_mail_receipts? && mybb? && value == 2 &&
          mail["sent"] && actual["sent"] && copy["read"] && current["read"] && copy["read_at"].is_a?(Integer) &&
          copy["read_at"].positive? && copy["read_at"] < expires && current["read_at"] == copy["read_at"] &&
          native["native_receipt"] == 0 && native["native_readtime"] == copy["read_at"] &&
          restore_completed!(mail, member, native)
        native["native_receipt"] = 2 if restored
        entries << { "role"=>"received", "member"=>member, "receipt"=>value, "baseline"=>baseline(native) }
        if restored
          issue.call(KIND, mail["id"], "Completed historical receipt restored to a retained read copy")
          "native"
        else
          reason = value == 1 ? "Pending historical receipt retained privately without renewing its request" :
            "Completed historical receipt retained privately without activating native tracking"
          issue.call(KIND, mail["id"], reason)
          "protected"
        end
      end
      @archive.append(binding, entries, expires: expires, store: store) if entries.any?
      decisions
    end

    def register(row, sequence) = @archive.register(row, sequence)
    def unresolved = @archive.unresolved

    def recover(reader, mail, ids:, adapter:, issue:, cutoff:)
      candidates = @archive.candidates(mail, ids: ids, cutoff: cutoff) { |sequence| reader.mail_receipt(sequence) }
      return unless candidates
      if candidates.empty?
        issue.call(KIND, mail["id"], "Earlier receipt could not be verified against native mail")
        return
      end
      snapshots = observed(mail, ids, adapter)
      mail.fetch("recipients").each do |copy|
        key = ["received", copy.fetch("member")]
        next unless copy["kept"] && candidates.key?(key)
        entry = candidates[key]
        native = snapshots[key.last]
        unless entry && native && baseline(native) == entry["baseline"]
          issue.call(KIND, mail["id"], "Earlier receipt changed or became ambiguous; current native state retained")
          next
        end
        # A current native parser observation must agree with the sealed
        # original. Disabled capture still recovers an unchanged archive.
        current = copy.dig("state", "receipt")
        next if current && current != entry["receipt"]
        (copy["state"] ||= {})["receipt"] = entry["receipt"]
      end
    end

    private

    def mybb? = @engine == "mybb18"

    def baseline(state)
      Digest::SHA256.hexdigest(JSON.generate([@engine, state.values_at("id", "read", "read_at", "native_receipt", "native_readtime")]))
    end

    def observed(mail, ids, adapter)
      copies = mail.fetch("recipients").select { |copy| copy["kept"] }
      unless mybb?
        return copies.to_h { |copy| [copy.fetch("member"), { "read"=>copy["read"], "read_at"=>copy["read_at"] }] }
      end
      fields = []
      fields << "receipt" if adapter.receipt_column?
      fields << "readtime" if adapter.read_time_column?
      native = @archive.mybb_rows(mail, ids, adapter, fields: ["status", *fields])
      copies.filter_map do |copy|
        member = copy.fetch("member")
        row = native[["received", member]]
        next unless row
        id, _, _, status, *values = row
        next unless status.is_a?(Integer) && status.between?(0, 4) && (status != 0) == copy["read"]
        values = fields.zip(values).to_h
        receipt = values["receipt"]
        next if adapter.receipt_column? && ![0, 1, 2].include?(receipt)
        [member, { "id"=>id, "read"=>copy["read"], "read_at"=>copy["read_at"],
          "native_receipt"=>receipt, "native_readtime"=>values["readtime"] }]
      end.to_h
    end

    def restore_completed!(mail, member, native)
      @db.require_transactional!(["privatemessages"]) unless @transactional
      @transactional = true
      id, time = native.values_at("id", "native_readtime")
      sender = mail.fetch("sender")
      # Both the earlier role mapping and this row lock must identify the
      # same received copy with the exact native read time. Never modify a
      # sent, draft, trash, pending, unread or already tracked row.
      condition = "pmid=#{Integer(id)} AND uid=#{Integer(member)} AND toid=#{Integer(member)} AND fromid=#{Integer(sender)} AND folder>0 AND folder NOT IN (2,3,4) AND status BETWEEN 1 AND 4 AND readtime=#{Integer(time)}"
      locked = @db.query("SELECT receipt FROM {prefix}privatemessages WHERE #{condition} FOR UPDATE").rows
      return false unless locked == [[0]]
      @db.query("UPDATE {prefix}privatemessages SET receipt=2 WHERE #{condition} AND receipt=0")
      raise Invalid, "Completed native receipt could not be verified" unless @db.query("SELECT receipt FROM {prefix}privatemessages WHERE #{condition}").rows == [[2]]
      true
    end
  end
end
