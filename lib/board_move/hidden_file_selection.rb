require "base64"
require "digest"
require "json"

module BoardMove
  # The pair belongs to the original archive. Neither half alone identifies
  # a file after two or more boards have been merged.
  class HiddenFileSelection
    attr_reader :origin, :id

    def initialize(selection)
      match = /\A([a-f0-9]{32}):([1-9][0-9]{0,18})\z/.match(selection.to_s)
      unless match && match[2].to_i < 2**63
        raise Invalid, "Set HIDDEN_FILE to the origin and attachment ID from the private review, separated by a colon"
      end
      @origin = match[1]
      @id = match[2].to_i
    end

    def matches?(row)
      [HiddenFile::HEAD, HiddenFile::PART].include?(row["kind"]) &&
        row["origin"] == origin && row["id"] == id
    end

    # Verify the full package, including the final manifest, before creating
    # a file. Never use an imported label as a path or an executable suffix.
    def extract(directory, destination)
      package = Package.new(directory)
      output = Pathname.new(destination.to_s)
      if output.extname != ".bin" || output.expand_path.ascend.include?(package.directory)
        raise Invalid, "Choose a new private .bin file outside the transfer"
      end
      header = bytes = nil
      package.each do |section|
        next unless section["type"] == "history"
        row = section.fetch("record")
        next unless matches?(row)
        if row["kind"] == HiddenFile::HEAD
          raise Invalid, "Repeated historical file" if header
          header = row
          bytes = String.new(capacity: row.dig("data", "size"), encoding: Encoding::BINARY)
        else
          raise Invalid, "Missing historical file header" unless header
          bytes << Base64.strict_decode64(row.dig("data", "payload"))
        end
      end
      raise Invalid, "Historical file unavailable" unless header && !HistoryRecord.expired?(header)
      data = header.fetch("data")
      unless bytes.bytesize == data.fetch("size") && Digest::SHA256.hexdigest(bytes) == data.fetch("sha256")
        raise Invalid, "Historical file failed verification"
      end
      BoardTransfer.new_file(output) do |out|
        begin
          out.write(bytes)
          out.flush
          out.fsync
        rescue StandardError
          out.close
          output.unlink if output.file?
          raise
        end
      end
      { bytes: bytes.bytesize }
    end

    def remove_from_board(apply: nil)
      ImportedHistory.transaction do
        fingerprint = Digest::SHA256.new
        fingerprint.update(JSON.generate(["forget hidden file", ApplicationRecord.connection_db_config.database, origin, id]))
        files = ImportedHistory.where(origin: origin, original_id: id, kind: [HiddenFile::HEAD, HiddenFile::PART])
        rows = bytes = 0
        files.lock.find_each(batch_size: 1) do |row|
          rows += 1
          bytes += row.byte_size.to_i
          fingerprint.update(JSON.generate(row.attributes_before_type_cast.sort))
        end
        raise Invalid, "Historical file unavailable" if rows.zero?
        approval = fingerprint.hexdigest
        if apply
          raise Invalid, "Changed file or selection. Rehearse again" unless approval == apply
          raise Invalid, "Changed record count" unless files.delete_all == rows
        end
        { records: rows, bytes: bytes, approval: approval }
      end
    end
  end
end
