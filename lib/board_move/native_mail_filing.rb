require "json"
require "digest"
require_relative "native_mail_copy_metadata"

module BoardMove
  # Restore an individual mailbox side's portable filing only when the
  # actual native fallback placement and the retained envelope still match.
  # The archive has no message content, deliveries or live folder writes.
  class NativeMailFiling
    KIND = "mail_filing".freeze
    TABLE = "mail_filings".freeze
    ENTRY_KEYS = %w[role member labels baseline].freeze

    def self.unpack(row)
      binding, entries = NativeMailCopyMetadata.unpack(row, kind: KIND, table: TABLE)
      retained = binding["recipients"].to_h
      seen = Set.new
      entries.each do |entry|
        unless entry.is_a?(Hash) && HistoryRecord.id?(entry["member"]) && entry["baseline"].is_a?(String) &&
            /\A[0-9a-f]{64}\z/.match?(entry["baseline"]) && seen.add?(entry.values_at("role", "member"))
          raise Invalid, "Invalid or repeated protected private folder entry"
        end
        MailItem.validate_labels!(entry["labels"])
        if entry["role"] == "sent"
          valid = entry.keys.sort == ENTRY_KEYS.sort && binding["sent"] && entry["member"] == binding["sender"]
        else
          valid = entry["role"] == "received" && entry.keys.sort == (ENTRY_KEYS + ["inbox"]).sort &&
            [true, false].include?(entry["inbox"]) && (retained.fetch(entry["member"], 0) & NativeMailIdentity::KEPT) != 0
        end
        raise Invalid, "Private folder entry does not belong to a retained copy" unless valid
      end
      [binding, entries]
    rescue JSON::ParserError, KeyError
      raise Invalid, "Unreadable protected mail filing"
    end

    def initialize(db, engine)
      @db, @engine = db, engine
      @archive = NativeMailCopyMetadata.new(db, engine, self.class)
      @definitions = {}
    end

    # The normal adapter may omit some or all of an original filing. Observe
    # the newly written copy using the same stock reader used on return.
    # The caller binds stable review decisions, not newly allocated native IDs.
    def save(mail, ids:, expires:, issue:, store:)
      wanted = placements(mail).reject { |_, placement| placement[0].empty? }
      return [] if wanted.empty? || !store
      binding, actual, snapshots = @archive.observed(mail, ids: ids) { |row, native_ids, adapter| snapshots(row, native_ids, adapter) }
      unless actual
        issue.call("mail_filing", mail["id"], "Native private folder placement could not be verified for protected return")
        return ["unverified"]
      end
      entries = []
      actual_placements = placements(actual)
      review = wanted.map do |key, requested|
        current = actual_placements[key]
        next ["native", current] if same_placement?(requested, current)
        baseline, native_names = definition_baseline(snapshots[key], key.last, requested[0])
        if current && baseline
          role, member = key
          entry = { "role" => role, "member" => member, "labels" => requested[0], "baseline" => baseline }
          entry["inbox"] = requested[1] if role == "received"
          entries << entry
          ["protected", current, native_names]
        else
          issue.call("mail_filing", mail["id"], "A native private folder placement could not be bound to a retained copy")
          ["unverified"]
        end
      end
      if entries.any?
        @archive.append(binding, entries, expires: expires, store: store)
        issue.call("mail_filing", mail["id"], "Unrepresented private folder placements retained in expiring protected history")
      end
      review
    end

    def register(row, sequence) = @archive.register(row, sequence)
    def unresolved = @archive.unresolved

    # Use the adapter's unchanged native row for the identity check. The
    # caller may already have recovered separate fields for package output.
    # Never synthesize a mailbox copy.
    def recover(reader, mail, ids:, adapter:, issue:, cutoff: nil)
      candidates = @archive.candidates(mail, ids: ids, cutoff: cutoff) { |sequence| reader.mail_filing(sequence) }
      return unless candidates
      if candidates.empty?
        issue.call("mail_filing", mail["id"], "Earlier private filing could not be verified against native mail")
        return
      end
      snapshots = snapshots(mail, ids, adapter)
      remaining = placements(mail)
      copies = mail.fetch("recipients").select { |copy| copy["kept"] }.to_h { |copy| [copy.fetch("member"), copy] }
      candidates.each do |key, entry|
        next unless remaining.key?(key) # deleted side stays deleted
        baseline, = definition_baseline(snapshots[key], key.last, entry.fetch("labels")) if entry
        unless entry && baseline == entry["baseline"]
          issue.call("mail_filing", mail["id"], "Earlier private folder placement changed or became ambiguous; native placement retained")
          next
        end
        role, member = key
        if role == "sent"
          mail["sent_labels"] = entry.fetch("labels")
        else
          copy = copies.fetch(member)
          copy["labels"] = entry.fetch("labels")
          entry["inbox"] ? copy.delete("inbox") : copy["inbox"] = false
        end
      end
    end

    private

    def placements(mail)
      result = {}
      result[["sent", mail.fetch("sender")]] = [mail.fetch("sent_labels", []), true] if mail.fetch("sent")
      mail.fetch("recipients").each do |copy|
        result[["received", copy.fetch("member")]] = [copy.fetch("labels", []), copy.fetch("inbox", true)] if copy.fetch("kept")
      end
      result
    end

    def same_placement?(wanted, actual)
      actual && wanted[0].sort == actual[0].sort && wanted[1] == actual[1]
    end

    # Fold native folder IDs into the normalized placement digest. Unknown
    # or unrepresentable new native folders must not look like the old inbox.
    def snapshots(mail, ids, adapter)
      raw = if @engine == "mybb18"
        @archive.mybb_rows(mail, ids, adapter).transform_values { |id, _, folder| [id, folder] }
      elsif @engine.start_with?("phpbb")
        @archive.phpbb_rows(mail, ids.fetch(0)).transform_values { |_, folder| folder }
      else
        smf_folders(mail, ids.fetch(0))
      end
      placements(mail).each_with_object({}) do |(key, placement), result|
        if raw.key?(key)
          result[key] = Digest::SHA256.hexdigest(JSON.generate([raw[key], placement[0].sort, placement[1]]))
        end
      end
    end

    # If an original unassigned name was nevertheless installed as a native
    # folder, later removal/rename must not recreate it through an archived
    # filing. Unrelated definitions do not affect this owner's named filing.
    def definition_baseline(placement, member, wanted)
      return unless placement
      unless @definitions.key?(member)
        names = Set.new
        invalid = false
        definition_adapter.each_folder(members: Set[member], issue: ->(*) { invalid = true }) do |owner, name|
          invalid = true unless owner == member && names.add?(name)
        end
        @definitions.shift if @definitions.size >= 250
        @definitions[member] = invalid ? nil : names
      end
      names = @definitions[member]
      return unless names
      relevant = wanted.select { |name| names.include?(name) }.sort
      [Digest::SHA256.hexdigest(JSON.generate([placement, relevant])), relevant]
    end

    def definition_adapter
      @definition_adapter ||= if @engine.start_with?("smf")
        SmfMailLabels.new(@db, @engine)
      elsif @engine == "mybb18"
        MybbMailFolders.new(@db)
      else
        PhpbbMail.new(@db, @engine)
      end
    end

    def smf_folders(mail, id)
      result = {}
      result[["sent", mail.fetch("sender")]] = "sent" if mail.fetch("sent")
      folder_field = @engine == "smf20" ? "labels" : "in_inbox"
      rows = @db.query("SELECT id_member,#{folder_field} FROM {prefix}pm_recipients WHERE id_pm=#{id} AND deleted=0").rows.group_by(&:first)
      if @engine == "smf21" && label_links?
        links = @db.query(<<~SQL).rows
          SELECT l.id_member,p.id_label FROM {prefix}pm_labeled_messages p LEFT JOIN {prefix}pm_labels l ON l.id_label=p.id_label
          WHERE p.id_pm=#{id} ORDER BY p.id_label
        SQL
        return result if links.any? { |member, _| !member }
        label_ids = links.group_by(&:first)
      else
        label_ids = {}
      end
      rows.each do |member, records|
        result[["received", member]] = [records.first.last, label_ids.fetch(member, []).map(&:last)] if records.one?
      end
      result
    end

    def label_links?
      return @label_links if defined?(@label_links)
      @label_links = %w[pm_labels pm_labeled_messages].all? { |table| @db.table_names.include?(table) }
    end
  end
end
