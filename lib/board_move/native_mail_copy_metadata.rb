require "json"
require "digest"
require_relative "native_mail_identity"

module BoardMove
  # Common authenticated envelope binding for per-copy metadata that the
  # destination mailbox could not display. This class never writes native
  # mail or infers ownership from folder names or addressing alone.
  class NativeMailCopyMetadata
    CHUNK_BYTES = 160 * 1024

    def self.unpack(row, kind:, table:)
      raise Invalid, "Invalid protected mailbox metadata" unless row.is_a?(Hash) && row["data"].is_a?(Hash)
      data = row.fetch("data")
      unless row["kind"] == kind && ENGINES.include?(row["engine"]) && row["table"] == table &&
          HistoryRecord.id?(row["member"]) && row["original"] == { "member" => row["member"] } &&
          row.slice(*HistoryRecord::LINKS) == row["original"] && HistoryRecord.timestamp?(row["time"]) &&
          HistoryRecord.timestamp?(row["expires"]) && row["expires"] > row["time"] && data.keys.sort == %w[binding entries] &&
          data["binding"].is_a?(String) && data["binding"].bytesize < NativeMailIdentity::MAX_BYTES &&
          data["entries"].is_a?(String) && data["entries"].bytesize <= CHUNK_BYTES
        raise Invalid, "Invalid protected mailbox metadata"
      end
      binding = NativeMailIdentity.validate!(JSON.parse(data["binding"], max_nesting: 6, allow_duplicate_key: false))
      unless binding.values_at("engine", "sender", "time") == row.values_at("engine", "member", "time") &&
          binding["ids"].first == row["id"]
        raise Invalid, "Mismatched protected mailbox metadata"
      end
      entries = JSON.parse(data["entries"], max_nesting: 5, allow_duplicate_key: false)
      unless entries.is_a?(Array) && entries.size.between?(1, MailItem::MAX_RECIPIENTS + 1)
        raise Invalid, "Invalid protected mailbox metadata entries"
      end
      [binding, entries]
    rescue JSON::ParserError, KeyError
      raise Invalid, "Unreadable protected mailbox metadata"
    end

    def initialize(db, engine, codec)
      @db, @engine, @codec = db, engine, codec
      @identity = NativeMailIdentity.new(db, engine)
      @source = BoardTransfer::Source.new(db, engine)
      @sequences = Hash.new { |hash, key| hash[key] = [] }
      @pending = Set.new
    end

    def observed(mail, ids:)
      binding = @identity.capture(mail, ids: ids)
      return unless binding
      members = ([mail.fetch("sender")] + mail.fetch("recipients").map { |copy| copy.fetch("member") }).to_set
      adapter = MailItem.adapter(@db, @engine)
      adapter.separate_drafts! if @engine == "mybb18"
      rows = []
      adapter.read(members: members, decode: @source.method(:decode), plain: @source.method(:plain_text), issue: ->(*) {}, only_ids: ids) do |actual|
        actual_ids = @engine == "mybb18" ? adapter.current_ids : [actual.fetch("id")]
        next unless actual_ids.sort == ids.sort && @identity.matches?(binding, actual, ids: actual_ids)
        rows << [actual, yield(actual, actual_ids, adapter)]
      end
      [binding, *rows.first] if rows.one?
    end

    def append(binding, entries, expires:, store:)
      chunk_entries(entries) do |page|
        row = { "kind" => @codec::KIND, "table" => @codec::TABLE, "id" => binding["ids"].first,
          "member" => binding.fetch("sender"), "time" => binding.fetch("time"), "expires" => expires,
          "data" => { "binding" => JSON.generate(binding), "entries" => JSON.generate(page) } }
        store.append(HistoryRecord.build(row, engine: @engine, origin: SecureRandom.hex(16)))
      end
    end

    def register(row, sequence)
      raise Invalid, "Mismatched private mailbox metadata profile" unless row["engine"] == @engine
      return if HistoryRecord.expired?(row)
      binding, = @codec.unpack(row)
      binding.fetch("ids").each { |id| @sequences[id] << sequence }
      @pending.add(sequence)
    end

    def unresolved = @pending.size

    # Return nil for a letter without a live binding; an empty map means
    # candidate history was present but could not be authenticated against
    # this retained audience. Multiple competing sides are ambiguous.
    def candidates(mail, ids:, cutoff:)
      sequences = ids.flat_map { |id| @sequences.fetch(id, []) }.uniq
      return if sequences.empty? || (cutoff && cutoff <= Time.now.to_i)
      candidates = {}
      match_cache = {}
      sequences.each do |sequence|
        row = yield sequence
        next if HistoryRecord.expired?(row)
        binding, entries = @codec.unpack(row)
        digest = Digest::SHA256.hexdigest(row.dig("data", "binding"))
        match_cache[digest] = @identity.matches?(binding, mail, ids: ids) unless match_cache.key?(digest)
        next unless match_cache[digest]
        @pending.delete(sequence)
        entries.each do |entry|
          key = entry.values_at("role", "member")
          candidates[key] = candidates.key?(key) ? nil : entry
        end
      end
      candidates
    end

    # Read the physical row independently of read status and display
    # placement. Resolve the stock adapter's received/sent roles exactly.
    def mybb_rows(mail, ids, adapter, fields: [])
      check_fields!(fields)
      rows = @db.query("SELECT #{(%w[pmid uid folder] + fields).join(',')} FROM {prefix}privatemessages WHERE pmid IN (#{ids.join(',')})").rows.group_by(&:first)
      result = {}
      received = mail.fetch("recipients").select { |copy| copy.fetch("kept") }
      received_ids = received.map do |copy|
        member = copy.fetch("member")
        id = adapter.received_copy_id(member)
        record = rows[id]
        result[["received", member]] = record.first if record&.one? && record.first[1] == member
        id
      end
      if mail.fetch("sent")
        sender = mail.fetch("sender")
        remainder = ids - received_ids
        record = rows[remainder.first]
        result[["sent", sender]] = record.first if remainder.one? && record&.one? && record.first[1] == sender
      end
      result
    end

    def phpbb_rows(mail, id, fields: [])
      check_fields!(fields)
      rows = @db.query("SELECT #{(%w[user_id folder_id] + fields).join(',')} FROM {prefix}privmsgs_to WHERE msg_id=#{id} AND pm_deleted=0 AND folder_id NOT IN (-4,-3)").rows.group_by(&:first)
      result = {}
      keys = mail.fetch("recipients").filter_map { |copy| ["received", copy.fetch("member")] if copy.fetch("kept") }
      keys << ["sent", mail.fetch("sender")] if mail.fetch("sent")
      keys.group_by(&:last).each do |member, sides|
        records = rows.fetch(member, [])
        if sides.one? && records.one?
          result[sides.first] = records.first
        elsif sides.size == 2 && records.size == 2
          sent, received = records.partition { |record| [-1, -2].include?(record[1]) }
          if sent.one? && received.one?
            result[["sent", member]] = sent.first
            result[["received", member]] = received.first
          end
        end
      end
      result
    end

    private

    def check_fields!(fields)
      raise Invalid, "Invalid native mailbox columns" unless fields.all? { |name| /\A[a-z_]+\z/.match?(name) }
    end

    def chunk_entries(entries)
      page = []
      bytes = 2
      entries.each do |entry|
        size = JSON.generate(entry).bytesize + 1
        if bytes + size > CHUNK_BYTES && page.any?
          yield page
          page, bytes = [], 2
        end
        raise Invalid, "Oversized protected mailbox metadata entry" if bytes + size > CHUNK_BYTES
        page << entry
        bytes += size
      end
      yield page if page.any?
    end
  end
end
