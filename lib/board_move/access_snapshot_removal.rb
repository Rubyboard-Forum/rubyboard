require "digest"
require_relative "history_record"

module BoardMove
  # Remove one sealed generation on a stopped RubyBoard copy. Keep the
  # original receipt, present-day access evidence and other generations.
  class AccessSnapshotRemoval
    def initialize(source:, origin:)
      unless source.is_a?(String) && /\A[a-z0-9][a-z0-9_-]{0,39}\z/.match?(source) &&
          origin.is_a?(String) && /\A[a-f0-9]{32}\z/.match?(origin)
        raise Invalid, "Choose one source and one access snapshot"
      end
      @source = source
      @origin = origin
    end

    def run(apply: nil)
      ImportedHistory.transaction do
        parts = ImportedHistory.where(source: @source, origin: @origin)
        digest = Digest::SHA256.new
        digest << JSON.generate(["forget-access", ImportedHistory.connection_db_config.database, @source, @origin])
        verifier = AccessSnapshot::Verifier.new
        count = 0
        parts.find_each(cursor: %i[original_id id], batch_size: 8) do |part|
          text = part.payload
          row = JSON.parse(text, allow_duplicate_key: false)
          verify_part!(part, row)
          verifier.accept(row)
          digest << JSON.generate([part.id, text])
          count += 1
        end
        verifier.finish!
        raise Invalid, "Access snapshot missing" if count.zero?
        if apply
          raise Invalid, "Rehearse this removal again" unless digest.hexdigest == apply
          raise Invalid, "Access snapshot changed" unless parts.delete_all == count
        end
        { snapshot_parts: count, approval: digest.hexdigest, removed: !apply.nil? }
      end
    rescue JSON::JSONError, ActiveRecord::Encryption::Errors::Decryption
      raise Invalid, "Cannot verify the stored access snapshot", cause: nil
    end

    private

    def verify_part!(part, row)
      if part.kind != AccessSnapshot::KIND || part.original_table != AccessSnapshot::TABLE ||
          part.occurred_at || part.expires_at || part.pending_file || part.byte_size ||
          HistoryRecord::LINKS.any? { |key| part["#{key}_id"] } || !row.is_a?(Hash) ||
          row.values_at("kind", "origin", "engine", "id") != [part.kind, @origin, part.engine, part.original_id]
        raise Invalid, "Inconsistent access snapshot"
      end
    end
  end
end
