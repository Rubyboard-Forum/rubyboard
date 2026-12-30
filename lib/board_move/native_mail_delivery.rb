require_relative "native_mail_copy_metadata"

module BoardMove
  # These markers describe an owner's retained copy of earlier mail. They are
  # independent of its read state, visibility, labels and inbox placement.
  # In particular, forwarding a received copy and receiving a forwarded
  # message are different events and are never translated into each other.
  class NativeMailDelivery
    KIND = "mail_delivery".freeze
    TABLE = "mail_deliveries".freeze
    MARKERS = %w[replied forwarded forwarded_message].freeze
    ENTRY_KEYS = %w[role member markers baseline].freeze

    def self.requested?(mail)
      mail.key?("sent_state") || mail.fetch("recipients").any? do |copy|
        copy["kept"] && (copy.fetch("state", {}).except("receipt").any? || MARKERS.any? { |key| copy[key] == true })
      end
    end

    def self.unpack(row)
      binding, entries = NativeMailCopyMetadata.unpack(row, kind: KIND, table: TABLE)
      retained = binding["recipients"].to_h
      seen = Set.new
      entries.each do |entry|
        unless entry.is_a?(Hash) && (entry.keys - ["state"]).sort == ENTRY_KEYS.sort &&
            HistoryRecord.id?(entry["member"]) && seen.add?(entry.values_at("role", "member")) &&
            entry["baseline"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(entry["baseline"])
          raise Invalid, "Invalid protected copy status entry"
        end
        eligible = case entry["role"]
        when "sent" then binding["sent"] && binding["sender"] == entry["member"] && entry["markers"] == []
        when "received" then (retained.fetch(entry["member"], 0) & NativeMailIdentity::KEPT) != 0
        end
        markers = entry["markers"]
        unless eligible && markers.is_a?(Array) && (markers.any? || entry.key?("state")) &&
            markers == MARKERS.select { |key| markers.include?(key) }
          raise Invalid, "Invalid protected copy status markers"
        end
        if entry.key?("state")
          raise Invalid, "Receipt requires its own protected copy state" if entry["state"].is_a?(Hash) && entry["state"].key?("receipt")
          actions = entry["role"] == "received" ? markers : nil
          MailItem.validate_state!(entry["state"], row["time"], row["expires"], actions: actions)
        end
      end
      [binding, entries]
    end

    def initialize(db, engine)
      @db, @engine = db, engine
      @archive = NativeMailCopyMetadata.new(db, engine, self.class)
    end

    def save(mail, ids:, expires:, issue:, store:)
      states = copy_states(mail)
      wanted = retained_markers(mail).select { |key, markers| markers.any? || states.key?(key) }
      return [] if wanted.empty? || !store
      binding, actual, baselines = @archive.observed(mail, ids: ids) { |row, native_ids, adapter| snapshots(row, native_ids, adapter) }
      unless actual
        issue.call("mail_delivery", mail["id"], "Native copy status could not be verified for protected return")
        return ["unverified"]
      end
      current = retained_markers(actual)
      native_states = copy_states(actual)
      entries = []
      review = wanted.map do |key, requested|
        markers = current[key]
        baseline = baselines[key]
        # Save only what did not fit. A subsequent unmark on phpBB or a
        # replacement action in MyBB must win over the original native value.
        missing = states.fetch(key, {}).dup
        native = native_states.fetch(key, {})
        missing.delete("important") if native["important"]
        if native["action"] == missing["action"] && native["action_at"] == missing["action_at"]
          missing.delete("action")
          missing.delete("action_at")
        end
        if markers == requested && missing.empty?
          ["native", markers]
        elsif markers && (markers - requested).empty? && baseline
          entry = { "role" => key.first, "member" => key.last, "markers" => requested, "baseline" => baseline }
          entry["state"] = missing if missing.any?
          entries << entry
          ["protected", markers, *missing.keys.sort]
        else
          issue.call("mail_delivery", mail["id"], "Original status could not be bound to a retained native copy")
          ["unverified"]
        end
      end
      if entries.any?
        @archive.append(binding, entries, expires: expires, store: store)
        issue.call("mail_delivery", mail["id"], "Unrepresented private copy status retained in expiring protected history")
      end
      review
    end

    def register(row, sequence) = @archive.register(row, sequence)
    def unresolved = @archive.unresolved

    def recover(reader, mail, ids:, adapter:, issue:, cutoff: nil)
      candidates = @archive.candidates(mail, ids: ids, cutoff: cutoff) { |sequence| reader.mail_delivery(sequence) }
      return unless candidates
      if candidates.empty?
        issue.call("mail_delivery", mail["id"], "Earlier copy status could not be verified against native mail")
        return
      end
      baselines = snapshots(mail, ids, adapter)
      copies = mail.fetch("recipients").select { |copy| copy["kept"] }.to_h { |copy| [copy.fetch("member"), copy] }
      candidates.each do |key, entry|
        sent = key.first == "sent"
        copy = sent ? (mail if mail["sent"]) : copies[key.last]
        next unless copy # A removed or excluded copy has no private flags.
        field = sent ? "sent_state" : "state"
        state = entry&.fetch("state", nil)
        # Importance is independent of action, read and filing changes. Never
        # restore a protected mark over a now-available native preference.
        if state && state["important"] && (!@engine.start_with?("phpbb") || !adapter.important_column?)
          (copy[field] ||= {})["important"] = true
        end
        unless entry && baselines[key] == entry["baseline"]
          issue.call("mail_delivery", mail["id"], "Earlier private copy status changed or became ambiguous; native status retained")
          next
        end
        entry.fetch("markers").each { |marker| copy[marker] = true }
        next unless state && state["action"]
        next if copy.dig(field, "action_at") || (copy.dig(field, "action") && copy.dig(field, "action") != state["action"])
        next if cutoff && state["action_at"] && state["action_at"] >= cutoff
        (copy[field] ||= {}).merge!(state.slice("action", "action_at"))
      end
    end

    private

    def copy_states(mail)
      result = {}
      result[["sent", mail["sender"]]] = mail["sent_state"] if mail["sent"] && mail["sent_state"]
      mail.fetch("recipients").each do |copy|
        state = copy.fetch("state", {}).except("receipt")
        result[["received", copy["member"]]] = state if copy["kept"] && state.any?
      end
      result
    end

    def retained_markers(mail)
      result = {}
      result[["sent", mail["sender"]]] = [] if mail["sent"]
      mail.fetch("recipients").each_with_object(result) do |copy, result|
        result[["received", copy.fetch("member")]] = MARKERS.select { |key| copy[key] == true } if copy.fetch("kept")
      end
    end

    # Hash only actual native action markers and stable copy identity. A
    # read/unread bit may change without discarding earlier action evidence.
    # Malformed raw flags, changed schema or ambiguous self-deliveries do
    # not match even when a native reader omits their portable marker.
    def snapshots(mail, ids, adapter)
      raw = if @engine == "mybb18"
        fields = adapter.action_time_column? ? %w[status statustime] : ["status"]
        @archive.mybb_rows(mail, ids, adapter, fields: fields).filter_map do |key, row|
          id, _, _, status, action_at = row
          next unless status.is_a?(Integer) && status.between?(0, 4)
          # Earlier versions always wrote zero. Preserve their baseline, but
          # a newer timestamp (even for the same action) supersedes history.
          raw = [id, status >= 3 ? status : 0]
          raw << action_at if fields.size == 2 && action_at != 0
          [key, raw]
        end.to_h
      elsif @engine.start_with?("phpbb")
        columns = phpbb_status_columns
        @archive.phpbb_rows(mail, ids.fetch(0), fields: columns).filter_map do |key, row|
          values = row.drop(2)
          [key, columns.zip(values)] if values.all? { |value| [0, 1].include?(value) }
        end.to_h
      else
        # SMF has no sender action column. The sender side is authenticated
        # separately in the envelope, even on mail to oneself.
        smf_status(ids.fetch(0)).merge(["sent", mail["sender"]] => [])
      end
      retained_markers(mail).each_with_object({}) do |(key, markers), result|
        result[key] = Digest::SHA256.hexdigest(JSON.generate([raw[key], markers])) if raw.key?(key)
      end
    end

    def phpbb_status_columns
      @phpbb_status_columns ||= begin
        present = @db.query(<<~SQL).rows.flatten
          SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE()
          AND table_name='{prefix}privmsgs_to' AND column_name IN ('pm_replied','pm_forwarded')
        SQL
        %w[pm_replied pm_forwarded] & present
      end
    end

    def smf_status(id)
      rows = @db.query("SELECT id_member,is_read FROM {prefix}pm_recipients WHERE id_pm=#{id} AND deleted=0").rows.group_by(&:first)
      rows.filter_map do |member, records|
        value = records.first.last
        [["received", member], value & 2] if records.one? && value.is_a?(Integer) && value.between?(0, 3)
      end.to_h
    end
  end
end
