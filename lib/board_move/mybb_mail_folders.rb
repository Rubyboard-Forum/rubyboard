require "cgi"
require "set"

module BoardMove
  # MyBB's per-owner mailbox folders use id**escaped-name entries separated
  # by $%%$. A header or another participant's folder is never consulted.
  class MybbMailFolders
    DEFAULT = '0**$%%$1**$%%$2**$%%$3**$%%$4**'.freeze
    SEPARATOR = '$%%$'.freeze
    MAX_ID = 65_535
    MAX_BYTES = 256 * 1024
    ENTITIES = { "amp" => "&", "lt" => "<", "gt" => ">", "quot" => '"' }.freeze

    Entry = Struct.new(:id, :raw, :label, keyword_init: true)

    def self.valid_label?(value)
      value.is_a?(String) && value.valid_encoding? && value == value.strip && value.length.between?(1, 100) &&
        value.match?(/[^[:space:]]/) && !value.match?(/[[:cntrl:]\u2028\u2029]/) && !value.include?(SEPARATOR)
    end

    # Decode the exact stock HTML entity representation once. Numeric
    # references can identify literal punctuation and Unicode, but invalid
    # scalars, unknown entities and raw HTML are held for manual review.
    def self.decode_label(raw)
      return unless raw.is_a?(String) && raw.valid_encoding? && !raw.match?(/[<>"]/)
      return if raw.match?(/&(?!amp;|lt;|gt;|quot;|#\d{1,7};)/)
      invalid = false
      value = raw.gsub(/&(amp|lt|gt|quot);|&#(\d{1,7});/) do |encoded|
        if Regexp.last_match(1)
          ENTITIES.fetch(Regexp.last_match(1))
        else
          scalar = Regexp.last_match(2).to_i
          if scalar.between?(1, 0x10ffff) && !scalar.between?(0xd800, 0xdfff)
            [scalar].pack("U")
          else
            invalid = true
            encoded
          end
        end
      end
      value if !invalid && valid_label?(value)
    end

    def self.parse(raw)
      return unless raw.is_a?(String) && raw.valid_encoding? && raw.bytesize <= MAX_BYTES
      return [] if raw.empty?
      ids = {}
      entries = raw.split(SEPARATOR, -1).map do |entry|
        key, name = entry.split("**", 2)
        return unless key && name && /\A(?:0|[1-9]\d{0,4})\z/.match?(key)
        id = key.to_i
        return unless id <= MAX_ID && !ids.key?(id)
        ids[id] = true
        Entry.new(id: id, raw: name, label: decode_label(name))
      end
      entries
    end

    def initialize(db, fits: nil)
      @db, @fits = db, fits || method(:fits_pmfolders?)
      @source = {}
    end

    def each_folder(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      return unless available?

      members.each_slice(50) do |batch|
        ids = batch.select { |id| owner_id?(id) }
        next if ids.empty?
        rows = @db.query(<<~SQL).rows
          SELECT uid,CASE WHEN OCTET_LENGTH(pmfolders)<=#{MAX_BYTES} THEN pmfolders END
          FROM {prefix}users WHERE uid IN (#{ids.join(',')}) ORDER BY uid
        SQL
        rows.group_by(&:first).each do |owner, records|
          entries = self.class.parse(records.first.last) if records.one?
          unless entries && (entries.empty? || complete?(entries))
            issue.call("mail_folder", owner, "MyBB mailbox folder structure is ambiguous or incomplete")
            next
          end
          counts = entries.map(&:label).tally
          entries.each do |entry|
            next if entry.id < 5
            if entry.label && counts[entry.label] == 1
              yield owner, entry.label
            else
              issue.call("mail_folder", owner, "MyBB custom folder has an unsafe or duplicate label")
            end
          end
        end
      end
    end

    def install_folder(member:, name:, issue:)
      report = ->(reason) { issue.call("mail_folder", member, reason) }
      !!claim(member, name, report, definition: true)
    end

    def label(owner, folder, issue:, id:)
      return unless folder >= 5
      entries = source_entries(owner)
      entry = entries&.find { |item| item.id == folder }
      if entry&.label && entries.count { |item| item.id >= 5 && item.label == entry.label } == 1
        return entry.label
      end
      issue.call("message", id, "MyBB custom folder has missing, ambiguous or unsafe metadata; default placement retained")
      nil
    end

    def assign(owner, name, issue:, id:)
      report = ->(reason) { issue.call("message", id, "#{reason}; default placement retained") }
      claim(owner, name, report, definition: false)
    end

    private

    def claim(owner, name, report, definition:)
      unless owner_id?(owner) && self.class.valid_label?(name) && available? && mailbox_storage?
        return unavailable(report, "MyBB custom folder name or storage unrepresentable")
      end
      unless @transactional_checked
        begin
          @db.require_transactional!(%w[users privatemessages])
        rescue Invalid
          return unavailable(report, "MyBB folder storage requires transactional tables")
        end
        @transactional_checked = true
      end
      result = @db.query(<<~SQL)
        SELECT CASE WHEN OCTET_LENGTH(pmfolders)<=#{MAX_BYTES} THEN pmfolders END
        FROM {prefix}users WHERE uid=#{owner} FOR UPDATE
      SQL
      unless result.in_transaction? && result.rows.one? && result.rows.first.first
        return unavailable(report, "MyBB mailbox owner or transactional storage unavailable")
      end
      raw = result.rows.first.first
      raw = DEFAULT if raw.empty?
      entries = self.class.parse(raw)
      unless entries && complete?(entries) &&
          entries.all? { |entry| entry.label || (entry.id < 5 && entry.raw.empty?) }
        return unavailable(report, "MyBB existing folder definition is incomplete or unsafe")
      end
      matches = entries.select { |entry| entry.label == name }
      return matches.first.id if matches.one? && matches.first.id >= 5
      return unavailable(report, "MyBB existing custom folder name is ambiguous") if matches.any?
      return unavailable(report, "MyBB new folder exceeds the native form limit") if definition && name.length > 30

      # An absent folder definition may still have native mail rows. Never
      # reuse an ID that already belongs to such a copy.
      used = @db.query("SELECT DISTINCT folder FROM {prefix}privatemessages WHERE uid=#{Integer(owner)} AND folder>=5").rows.flatten
      taken = (entries.map(&:id) + used).to_set
      native = [4, taken.max].max + 1
      native = (5..MAX_ID).find { |folder| !taken.include?(folder) } if native > MAX_ID
      return unavailable(report, "MyBB native folder IDs exhausted") unless native
      value = "#{raw}#{SEPARATOR}#{native}**#{CGI.escapeHTML(name)}"
      unless value.bytesize <= MAX_BYTES && @fits.call(value)
        return unavailable(report, "MyBB folder definition exceeds native text or character set limits")
      end
      @db.update("users", "uid", owner, pmfolders: value)
      @source.delete(owner)
      native
    end

    def owner_id?(id) = id.is_a?(Integer) && id.between?(1, 2**32 - 1)

    def complete?(entries)
      (0..4).all? { |folder| entries.any? { |entry| entry.id == folder } }
    end

    def mailbox_storage?
      return @mailbox_storage if defined?(@mailbox_storage)
      @mailbox_storage = @db.query(<<~SQL).rows.size == 2
        SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}privatemessages' AND column_name IN ('uid','folder')
      SQL
    end

    def fits_pmfolders?(value)
      length, bytes, charset = @storage ||= @db.query(<<~SQL).rows.first
        SELECT CHARACTER_MAXIMUM_LENGTH, CHARACTER_OCTET_LENGTH, CHARACTER_SET_NAME
        FROM information_schema.columns WHERE table_schema=DATABASE()
        AND table_name='{prefix}users' AND column_name='pmfolders'
      SQL
      return false if value.length > length.to_i || value.bytesize > bytes.to_i
      return true if charset == "utf8mb4"
      return value.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      charset && value.ascii_only?
    end

    def available?
      return @available if defined?(@available)
      @available = @db.table_names.include?("users") && @db.query("SELECT 1 FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}users' AND column_name IN ('uid','pmfolders')").rows.size == 2
    end

    def source_entries(owner)
      return @source[owner] if @source.key?(owner)
      @source[owner] = if available?
        self.class.parse(@db.query("SELECT pmfolders FROM {prefix}users WHERE uid=#{Integer(owner)}").rows.dig(0, 0))
      end
    end

    def unavailable(report, reason)
      report.call(reason)
      nil
    end
  end
end
