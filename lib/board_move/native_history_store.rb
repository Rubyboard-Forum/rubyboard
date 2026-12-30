require "set"
require_relative "history_cipher"
require_relative "history_record"

module BoardMove
  # The PHP forum's own moderation tables can trigger actions, expose
  # evidence to a wider staff group or attribute it to a new administrator.
  # Keep the protected archive separate. Only the offline tool holds the key.
  class NativeHistoryStore
    TABLE = "rubyboard_history"
    # A full encrypted attachment part is about 700 KiB. Bound the raw
    # query result as well as the size of an individual decoded file.
    PAGE = 12

    attr_reader :count

    def initialize(db, engine, cipher)
      @db, @engine, @cipher = db, engine, cipher
    end

    # This is the only DDL, run by the explicit prepare-history command.
    # MariaDB DDL commits implicitly and must never run inside a rehearsal.
    def prepare!
      raise Invalid, "History storage already exists" if @db.table_names.include?(TABLE)
      @db.require_transactional!([@engine.start_with?("smf") ? "members" : "users"])
      @db.query(<<~SQL)
        CREATE TABLE {prefix}rubyboard_history (
          seq BIGINT UNSIGNED NOT NULL PRIMARY KEY,
          entry MEDIUMTEXT CHARACTER SET ascii COLLATE ascii_bin NOT NULL
        ) ENGINE=InnoDB
      SQL
      @archive = SecureRandom.hex(16)
      @count = 0
      @digest = Digest::SHA256.new
      @db.insert(TABLE, seq: 0, entry: manifest)
    end

    # The manifest authenticates the number and order of stored records.
    # Hold its row lock through the same transaction as the imported posts.
    def read(writing: false)
      @read_manifest = nil
      @writing = false
      raise Invalid, "Run prepare-history on the destination first" unless @db.table_names.include?(TABLE)
      @db.require_transactional!([TABLE])
      @existing_origins = {} if writing
      @pending_streams = stream_verifiers if writing
      lock = writing ? " FOR UPDATE" : ""
      initial = @db.query("SELECT entry FROM {prefix}rubyboard_history WHERE seq=0#{lock}")
      token = initial.rows.dig(0, 0)
      header = @cipher.open(token, ["manifest", @engine])
      unless header.is_a?(Hash) && header["archive"].is_a?(String) && /\A[a-f0-9]{32}\z/.match?(header["archive"]) &&
          header["count"].is_a?(Integer) && header["count"] >= 0
        raise Invalid, "Invalid native history manifest"
      end
      @archive, @count = header["archive"], 0
      streams = stream_verifiers
      @digest = Digest::SHA256.new
      loop do
        rows = @db.query("SELECT seq,entry FROM {prefix}rubyboard_history WHERE seq>#{@count} ORDER BY seq LIMIT #{PAGE}#{lock}").rows
        rows.each do |seq, value|
          @count += 1
          raise Invalid, "Nonconsecutive history records" unless seq == @count
          @digest.update(value + "\n")
          row = HistoryRecord.validate!(@cipher.open(value, context(seq)))
          streams.each { |stream| stream.accept(row) }
          @existing_origins[row.fetch("origin")] = true if writing
          yield row if block_given?
        end
        break if rows.size < PAGE
      end
      streams.each(&:finish!)
      unless header["count"] == @count && header["digest"] == @digest.hexdigest
        raise Invalid, "Incomplete native history"
      end
      @original = [@archive, @count, @digest.hexdigest]
      @read_manifest = token if initial.in_transaction?
      @writing = writing
      self
    end

    # A caller indexes header sequence numbers during read, then requests
    # only accepted images in the same snapshot. Include the manifest in the
    # first page so an index cannot silently follow a resequenced archive.
    def image_records(first, parts)
      unless @read_manifest && first.is_a?(Integer) && first.positive? &&
          parts.is_a?(Integer) && parts.between?(1, ProtectedImage::MAX_PARTS) && first + parts <= @count
        raise Invalid, "Invalid original image range or missing verified history"
      end
      return enum_for(__method__, first, parts) unless block_given?
      verifier = ProtectedImage::Verifier.new(engine: @engine)
      verified_range(first, first + parts) do |seq, row|
        if seq == first
          unless row["kind"] == ProtectedImage::HEAD && row.dig("data", "parts") == parts
            raise Invalid, "Invalid original image segment"
          end
        elsif row["kind"] != ProtectedImage::PART
          raise Invalid, "Unexpected original image part"
        end
        verifier.accept(row)
        yield row
      end
      verifier.finish!
    end

    def fallback_poll(first, length)
      raise Invalid, "Incomplete protected poll" if first + length - 1 > @count
      verified_range(first, first + length - 1) { |_, row| yield row }
    end

    def drafts(ranges, kinds, &block)
      decoder = ProtectedDraft::Decoder.new(engine: @engine, &block)
      ranges.each do |first, last|
        verified_range(first, last) do |_, row|
          raise Invalid, "Unexpected draft record" unless kinds.include?(row["kind"])
          decoder.accept(row)
        end
      end
      decoder.finish!
    end

    def file_details(sequence)
      verified_range(sequence, sequence) do |_, row|
        raise Invalid, "Unexpected protected file details" unless row["kind"] == NativeFileDetails::KIND
        return row
      end
    end

    # Keep only integer copy-to-sequence links in the reader, never all
    # original private subjects or their full recipient lists.
    def mail_subject(sequence)
      verified_range(sequence, sequence) do |_, row|
        raise Invalid, "Unexpected protected mail subject" unless row["kind"] == "mail_subject"
        return row
      end
    end

    def member_evidence(sequences)
      owners = sequences.invert
      result = {}
      owners.keys.sort.slice_when { |a, b| b != a + 1 }.each do |range|
        verified_range(range.first, range.last) do |sequence, row|
          member = owners.fetch(sequence)
          unless row["kind"] == MemberEvidence::KIND && row["member"] == member
            raise Invalid, "Unexpected protected account"
          end
          result[member] = row.fetch("data")
        end
      end
      result
    end

    def member_signature(sequence, member)
      verified_range(sequence, sequence) do |_, row|
        unless row["kind"] == SignatureRecord::KIND && row["member"] == member
          raise Invalid, "Unexpected protected signature"
        end
        return row.fetch("data")
      end
    end

    def mail_deadline(sequence)
      verified_range(sequence, sequence) do |_, row|
        raise Invalid, "Unexpected protected mail deadline" unless row["kind"] == NativeMailDeadline::KIND
        return row
      end
    end

    def mail_filing(sequence)
      verified_range(sequence, sequence) do |_, row|
        raise Invalid, "Unexpected protected mail filing" unless row["kind"] == NativeMailFiling::KIND
        return row
      end
    end

    def mail_read_time(sequence)
      verified_range(sequence, sequence) do |_, row|
        raise Invalid, "Unexpected protected read time" unless row["kind"] == NativeMailReadTime::KIND
        return row
      end
    end

    def mail_details(sequence)
      verified_range(sequence, sequence) do |_, row|
        raise Invalid, "Unexpected protected mail details" unless row["kind"] == NativeMailDetails::KIND
        return row
      end
    end

    def mail_receipt(sequence)
      verified_range(sequence, sequence) do |_, row|
        raise Invalid, "Unexpected protected recipient receipt" unless row["kind"] == NativeMailReceipts::KIND
        return row
      end
    end

    def mail_delivery(sequence)
      verified_range(sequence, sequence) do |_, row|
        raise Invalid, "Unexpected protected recipient status" unless row["kind"] == NativeMailDelivery::KIND
        return row
      end
    end

    def append(row)
      raise Invalid, "History is read only" unless @writing
      @read_manifest = nil
      HistoryRecord.validate!(row)
      raise Invalid, "Protected history already moved to this destination" if @existing_origins.key?(row.fetch("origin"))
      @pending_streams.each { |stream| stream.accept(row) }
      @count += 1
      token = @cipher.seal(row, context(@count))
      @db.insert(TABLE, seq: @count, entry: token)
      @digest.update(token + "\n")
    end

    def finish
      raise Invalid, "History is read only" unless @writing
      @pending_streams.each(&:finish!)
      @db.update(TABLE, "seq", 0, entry: manifest)
      @read_manifest = nil
      @writing = false
    end

    def prune(apply: nil)
      cutoff = Time.now.to_i
      rebuild("prune", apply) { |row| HistoryRecord.expired?(row, cutoff) }
    end

    def remove_access_snapshot(origin:, apply: nil)
      unless origin.is_a?(String) && /\A[a-f0-9]{32}\z/.match?(origin)
        raise Invalid, "Set ACCESS_SNAPSHOT to the snapshot ID from the private access review"
      end
      rebuild(["remove_access_snapshot", origin], apply, missing: "Access snapshot missing") do |row|
        row["kind"] == AccessSnapshot::KIND && row["origin"] == origin
      end
    end

    def remove_image_originals(kind:, id:, apply: nil)
      all = kind.nil? && id.nil?
      unless all || (ProtectedImage::OWNER.key?(kind) && HistoryRecord.id?(id))
        raise Invalid, "Choose an image or avatar and its native ID, or all originals"
      end
      rebuild(["remove_image_originals", kind, id], apply) do |row|
        next false unless [ProtectedImage::HEAD, ProtectedImage::PART].include?(row["kind"])
        # Every part carries the same validated post or member reference
        # as its header. The two native ID sequences can overlap.
        all || (row["id"] == id && row.key?(ProtectedImage::OWNER.fetch(kind)))
      end
    end

    def remove_file_details(post:, apply: nil)
      unless post == "all" || HistoryRecord.id?(post)
        raise Invalid, "Select a native post ID or all file details"
      end
      rebuild(["remove_file_details", post], apply, missing: "No protected file details found") do |row|
        row["kind"] == NativeFileDetails::KIND && (post == "all" || row["post"] == post)
      end
    end

    def remove_post_files(post:, apply: nil)
      unless post == "all" || HistoryRecord.id?(post)
        raise Invalid, "Select a native post ID or all held post files"
      end
      rebuild(["remove_post_files", post], apply) do |row|
        [ProtectedPostFile::HEAD, ProtectedPostFile::PART].include?(row["kind"]) &&
          (post == "all" || row["post"] == post)
      end
    end

    def remove_profile(member:, apply: nil)
      unless BoardMove::ENGINES.include?(@engine) && HistoryRecord.id?(member)
        raise Invalid, "Set PROFILE_MEMBER to the native member ID"
      end
      kinds = [MemberEvidence::KIND, SignatureRecord::KIND, MemberVisibility::BINDING, "profile_archive"]
      rebuild(["remove_profile", member], apply, missing: "No protected profile originals for this member") do |row|
        next false unless kinds.include?(row["kind"])
        raise Invalid, "Mismatched native profile" unless row["engine"] == @engine
        row["member"] == member
      end
    end

    def remove_drafts(owner:, apply: nil)
      unless BoardMove::ENGINES.include?(@engine) && HistoryRecord.id?(owner)
        raise Invalid, "Choose a supported private migration profile and set DRAFT_OWNER to the native member ID"
      end
      rebuild(["remove_drafts", owner], apply, missing: "No archived drafts for this member") do |row|
        (ProtectedDraft::KINDS.include?(row["kind"]) || row["kind"] == NativeMailDraftDeadline::KIND) && row["member"] == owner
      end
    end

    def remove_inbox(member:, apply: nil)
      unless BoardMove::ENGINES.include?(@engine) && HistoryRecord.id?(member)
        raise Invalid, "Choose a supported private migration profile and set INBOX_MEMBER to the native member ID"
      end
      seen = Set.new
      rebuild(["remove_inbox", member], apply, missing: "No protected inbox records for this member") do |row|
        next false unless row["kind"] == "inbox_original"
        raise Invalid, "Mismatched native inbox archive" unless row["engine"] == @engine
        raise Invalid, "Duplicate protected inbox record" unless seen.add?(row.values_at("origin", "id"))
        row["member"] == member || row.dig("data", "peer") == member
      end
    end

    def remove_hidden_file(selection, apply: nil)
      rebuild(["remove_hidden_file", selection.origin, selection.id], apply, missing: "Historical file unavailable") { |row| selection.matches?(row) }
    end

    def approval_input = @original

    private

    # Reuse the initial verification within the same transaction. The first
    # page includes the manifest to reject changed or resequenced tables.
    # Only the selected rows are fetched, even with large unrelated files.
    def verified_range(first, last)
      unless @read_manifest && first.is_a?(Integer) && first.positive? &&
          last.is_a?(Integer) && last.between?(first, @count)
        raise Invalid, "Invalid range or missing verified history"
      end
      cursor = first
      while cursor <= last
        prefix = cursor == first ? "seq=0 OR " : ""
        result = @db.query(<<~SQL)
          SELECT seq,entry FROM {prefix}rubyboard_history
          WHERE #{prefix}seq BETWEEN #{cursor} AND #{last} ORDER BY seq LIMIT #{PAGE}
        SQL
        rows = result.rows
        unless result.in_transaction? && (cursor != first || rows.shift == [0, @read_manifest]) && rows.any?
          raise Invalid, "Private records require the verified history snapshot"
        end
        rows.each do |seq, token|
          raise Invalid, "Missing private record" unless seq == cursor
          yield seq, HistoryRecord.validate!(@cipher.open(token, context(seq)))
          cursor += 1
        end
      end
    end

    def stream_verifiers
      [AccessSnapshot::Verifier.new, ProtectedMailFile::Verifier.new, ProtectedImage::Verifier.new(engine: @engine),
        ProtectedPostFile::Verifier.new(engine: @engine), HiddenFile::Verifier.new,
        ProtectedDraft::Verifier.new(engine: @engine)]
    end

    # Rebuild in sequence order. The destination index never exceeds the
    # last index read, so later keyset pages still cover the original rows.
    # Roll back every write on a bad seal, a changed review or a dry run.
    def rebuild(action, apply, missing: nil)
      kept = 0
      digest = Digest::SHA256.new
      dropped = Digest::SHA256.new
      @db.snapshot(write: true, commit: !apply.nil?) do
        read(writing: true) do |row|
          if yield(row)
            dropped.update("#{@count}\n")
            next
          end
          kept += 1
          token = @cipher.seal(row, context(kept))
          @db.update(TABLE, "seq", kept, entry: token)
          digest.update(token + "\n")
        end
        approval = Digest::SHA256.hexdigest(JSON.generate([action, @engine, @db.identity, @original, dropped.hexdigest]))
        raise Invalid, "Changed archive or removal selection. Rehearse again" unless apply.nil? || apply == approval
        removed = @count - kept
        raise Invalid, missing if missing && removed.zero?
        @db.query("DELETE FROM {prefix}rubyboard_history WHERE seq>#{kept}")
        @count, @digest = kept, digest
        finish
        [removed, approval]
      end
    end

    def context(seq) = ["native", @engine, @archive, seq]

    def manifest
      @cipher.seal({ archive: @archive, count: @count, digest: @digest.hexdigest }, ["manifest", @engine])
    end
  end
end
