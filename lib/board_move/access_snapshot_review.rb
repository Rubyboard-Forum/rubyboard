require "digest"
require "json"
require_relative "package"

module BoardMove
  # The receiving board has its own groups, grants and restrictions. Compare
  # historical evidence against the exact package used for the native write,
  # without evaluating that evidence as the current board's access policy.
  class AccessSnapshotReview
    class Inventory
      attr_reader :counts, :digest

      def initialize
        @counts = Hash.new(0)
        @digest = Digest::SHA256.new
      end

      def add(row)
        AccessRecord.validate!(row)
        @counts[row.fetch("type")] += 1
        @digest.update(JSON.generate(ordered_keys(row))).update("\n")
      end

      def same_as?(other)
        counts.any? && counts == other.counts && digest.digest == other.digest.digest
      end

      private

      # Object keys have no ordering in JSON. Preserve the order of the
      # records themselves and of all arrays, including duplicate entries.
      def ordered_keys(value)
        case value
        when Hash then value.sort.to_h.transform_values { |entry| ordered_keys(entry) }
        when Array then value.map { |entry| ordered_keys(entry) }
        else value
        end
      end
    end

    def self.compare(before, returned, via: nil, source: nil)
      unless (via.nil? && source.nil?) || (via && source.is_a?(String) && /\A[a-z0-9][a-z0-9_-]{0,39}\z/.match?(source))
        raise Invalid, "Use both the imported source name and the intermediate RubyBoard export"
      end
      original = Package.new(via || before)
      expected = Inventory.new
      original.each { |row| expected.add(row) if AccessRecord.kind?(row) }
      recovered = Inventory.new
      matches = 0
      if via
        raise Invalid, "Expected a RubyBoard export" unless original.engine == "rubyboard"
        first, retained = Inventory.new, Inventory.new
        Package.new(before).each { |row| first.add(row) if AccessRecord.kind?(row) }
      end
      # There can be several generations on one board. A second snapshot
      # claiming the same package is ambiguous even if the contents match.
      receive = lambda do |part, row|
        if part["engine"] == original.engine && part.dig("data", "approval") == original.approval
          recovered.add(row)
          # Only the selected imported board is in the first package.
          # The middle board may have acquired other communities since.
          if via && row["table"] == "previous_import" && row.dig("data", "source") == source
            text = row.dig("data", "record_json")
            raise Invalid, "Missing historical access data" unless text.is_a?(String)
            grant = JSON.parse(text, max_nesting: 5, allow_duplicate_key: false)
            raise Invalid, "Invalid historical access row" unless grant.is_a?(Hash)
            retained.add(grant)
          end
        end
      end
      Package.new(returned).each(on_access_record: receive) do |entry|
        next unless entry["type"] == "history"
        row = entry.fetch("record")
        if row["kind"] == AccessSnapshot::KIND && row["id"] == 1 &&
            row["engine"] == original.engine && row.dig("data", "approval") == original.approval
          matches += 1
        end
      end
      report = { ok: matches == 1 && expected.same_as?(recovered), matching_snapshots: matches,
        original: expected.counts.sort.to_h, archived: recovered.counts.sort.to_h }
      if via
        report[:earlier] = { ok: first.same_as?(retained), original: first.counts.sort.to_h, archived: retained.counts.sort.to_h }
        report[:ok] &&= report[:earlier][:ok]
      end
      report
    rescue Invalid, SystemCallError, JSON::JSONError, ArgumentError, KeyError, TypeError
      raise Invalid, "Cannot verify access evidence. Check both private packages and the history key.", cause: nil
    end

    # Plaintext is written only on an explicit offline review, never to the
    # terminal or an existing file. Validate before opening it and recheck
    # the complete package before keeping any output.
    def self.write(directory, destination)
      package = Package.new(directory)
      output = Pathname.new(destination.to_s)
      raise Invalid, "Choose a destination outside the transfer" if output.expand_path.ascend.include?(package.directory)
      snapshots = 0
      package.each do |entry|
        if entry["type"] == "history" && entry.dig("record", "kind") == AccessSnapshot::KIND && entry.dig("record", "id") == 1
          snapshots += 1
        end
      end
      raise Invalid, "No protected access snapshot in this transfer" if snapshots.zero?

      counts = Hash.new(0)
      BoardTransfer.new_file(output) do |file|
        begin
          receive = lambda do |part, row|
            counts[row.fetch("type")] += 1
            file.puts JSON.generate(snapshot: part.fetch("origin"), engine: part.fetch("engine"), record: row)
          end
          package.each(on_access_record: receive) { |_| }
          file.flush
          file.fsync
        rescue StandardError
          file.close
          output.unlink if output.file?
          raise
        end
      end
      { snapshots: snapshots, records: counts.sort.to_h }
    end
  end
end
