require "json"
require_relative "native_mail_identity"

module BoardMove
  # A native mailbox does not know RubyBoard's per-letter expiry. Preserve
  # its cutoff with a digest-only native binding. The durable metadata has
  # no history expiry: pruning body, subject or file archives must not let
  # the same retained native copies acquire a new return window.
  module NativeMailDeadline
    KIND = "mail_deadline".freeze
    TABLE = "mail_deadlines".freeze

    def self.binding!(row)
      data = row.fetch("data")
      unless row["kind"] == KIND && ENGINES.include?(row["engine"]) && row["table"] == TABLE &&
          HistoryRecord.id?(row["member"]) && row["original"] == { "member" => row["member"] } &&
          row.slice(*HistoryRecord::LINKS) == row["original"] && !row.key?("expires") && data.keys.sort == %w[binding cutoff] &&
          HistoryRecord.timestamp?(data["cutoff"]) && data["cutoff"] > row["time"] &&
          data["binding"].is_a?(String) && data["binding"].bytesize < NativeMailIdentity::MAX_BYTES
        raise Invalid, "Invalid protected mail deadline"
      end
      binding = NativeMailIdentity.validate!(JSON.parse(data["binding"], max_nesting: 6, allow_duplicate_key: false))
      unless binding.values_at("engine", "sender", "time") == row.values_at("engine", "member", "time") &&
          binding["ids"].first == row["id"]
        raise Invalid, "Mismatched protected mail deadline"
      end
      binding
    rescue JSON::ParserError
      raise Invalid, "Unreadable protected mail deadline"
    end

    # Keep only integer copy-to-history positions in the initial pass. A
    # grouped MyBB letter can contain several surviving IDs, and a reused ID
    # may have several earlier bindings. Never choose a later cutoff over
    # an authenticated matching earlier one.
    class Reader
      def initialize(db, engine)
        @identity = NativeMailIdentity.new(db, engine)
        @engine = engine
        @sequences = {}
        @mybb_sends = {} if engine == "mybb18"
      end

      def register(row, sequence)
        raise Invalid, "Mismatched private deadline profile" unless row["engine"] == @engine
        ids = NativeMailDeadline.binding!(row).fetch("ids")
        @mybb_sends[sequence] = row.values_at("member", "time") if @mybb_sends
        ids.each do |id|
          existing = @sequences[id]
          @sequences[id] = existing ? Array(existing) << sequence : sequence
        end
      end

      # MyBB stores rows per copy, without a shared letter ID. Only group
      # copies that point to the same set of authenticated deadlines. A
      # reallocated ID from a different sender or second gives no hint.
      # This only partitions candidates. recover still verifies every live
      # row and applies the earliest matching cutoff, including elapsed ones.
      def mybb_copy_set(id, sender, time)
        refs = @sequences[id]
        return unless refs && @mybb_sends

        keys = Array(refs).select { |seq| @mybb_sends.fetch(seq) == [sender, time] }
        keys unless keys.empty?
      end

      # An elapsed matched cutoff is deliberately returned. The next
      # import reviews it as expired, also in retained history mode. An ID
      # reused by an unmistakably different sender/date is a new letter. A
      # same-era changed or ambiguous letter cannot safely get a new window.
      def recover(reader, mail, ids:)
        sequences = ids.flat_map { |id| Array(@sequences[id]) }.uniq
        return [:unbound, nil] if sequences.empty?
        earlier = false
        cutoffs = []
        sequences.each do |sequence|
          row = reader.mail_deadline(sequence)
          binding = NativeMailDeadline.binding!(row)
          next unless row.values_at("member", "time") == mail.values_at("sender", "time")
          earlier = true
          next unless @identity.matches?(binding, mail, ids: ids)
          cutoffs << row.dig("data", "cutoff")
          yield row if block_given?
        end
        return [:matched, cutoffs.min] if cutoffs.any?
        [earlier ? :ambiguous : :reallocated, nil]
      end
    end
  end
end
