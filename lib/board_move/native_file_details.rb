require "digest"
require "json"
require_relative "source_file"
require_relative "native_image_identity"

module BoardMove
  # The PHP forum can rename a file or have no place to put its upload
  # date or comment. Recover the old values only for the exact file we
  # wrote, while its current label, bytes and post still match.
  class NativeFileDetails
    KIND = "post_file_details"
    FIELDS = %w[engine origin table kind id post original time data].freeze
    DATA = %w[media binding rendered details].freeze

    def self.validate!(row)
      data = row.fetch("data")
      unless row.keys.sort == FIELDS.sort && row["table"] == "attachments" && row["time"] == 0 &&
          row["original"] == { "post" => row["post"] } && ENGINES.include?(row["engine"]) &&
          data.keys.sort == DATA.sort && SourceFile::TYPES.include?(data["media"]) &&
          data.values_at("binding", "rendered").all? { |s| s.is_a?(String) && /\A[a-f0-9]{64}\z/.match?(s) } &&
          data["details"].is_a?(String) && data["details"].bytesize.between?(2, 450_000)
        raise Invalid, "Invalid protected file details"
      end
      SourceFile.validate!(JSON.parse(data["details"], max_nesting: 2, allow_duplicate_key: false))
    rescue JSON::ParserError
      raise Invalid, "Unreadable protected file details"
    end

    def initialize(db, engine, mode:, issue:)
      @engine, @issue = engine, issue
      @identity = NativeImageIdentity.new(db, engine, mode: mode) if BoardMove.preserve_post_files?
      @entries = {}
    end

    def enabled? = !@identity.nil?

    # The upload time can be public on the destination. Require the
    # operator's explicit choice even for a package carrying earlier details.
    def native_upload(row)
      enabled? ? row : row.except("source_file")
    end

    def save(history, row, id:, post:, rendered:)
      details = SourceFile.read(row)
      return unless details
      unless enabled?
        @issue.call(KIND, row.fetch("id"), "Original file details omitted from history. Review PRESERVE_POST_FILES before writing")
        return
      end
      media = row.fetch("type")
      binding = @identity.file_fingerprint(kind: media, id: id, post: post)
      raise Invalid, "Cannot verify the native attachment for original file details" unless binding
      data = { "media" => media, "binding" => binding, "rendered" => rendered, "details" => JSON.generate(details) }
      history.save_file_details(id, post, data)
    end

    # Index only sequence numbers. Retrieve the private fields on demand
    # from the same verified snapshot, one native attachment at a time.
    def register(row, sequence)
      raise Invalid, "Mismatched file details source" unless row["engine"] == @engine
      id = row.fetch("id")
      unless enabled?
        @issue.call(KIND, id, "Original file details remain encrypted. Review PRESERVE_POST_FILES before returning")
        return
      end
      @entries[id] = @entries.key?(id) ? nil : sequence
    end

    def recover(history, kind, bytes, attrs)
      return attrs.delete(:source_file) unless enabled?
      id, post = attrs.fetch_values(:id, :post)
      return unless @entries.key?(id)
      sequence = @entries.delete(id)
      if sequence
        row = history.file_details(sequence)
        data = row.fetch("data")
        if row["engine"] == @engine && row["id"] == id && row["post"] == post &&
            data["media"] == kind && data["rendered"] == Digest::SHA256.hexdigest(bytes) &&
            data["binding"] == @identity.file_fingerprint(kind: kind, id: id, post: post)
          attrs[:source_file] = self.class.validate!(row)
          return
        end
      end
      @issue.call(KIND, id, "The file, owner or native details changed or were ambiguous. Kept the current values")
    end

    def finish
      @entries.each_key { |id| @issue.call(KIND, id, "Original file details withheld because the native file was absent or excluded") }
      @entries.clear
    end
  end
end
