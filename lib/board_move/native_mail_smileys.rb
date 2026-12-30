require_relative "native_mail_identity"

module BoardMove
  # Only the per-letter smiley preference is eligible for native restoration.
  # The body remains the plain, escaped rendition written by the adapter.
  class NativeMailSmileys
    INTEGER_TYPES = %w[tinyint smallint mediumint int bigint].freeze
    TEXT_TYPES = %w[char varchar binary varbinary tinytext text mediumtext longtext].freeze

    def self.requested(details)
      return if details.nil?
      MailDetails.validate!(details)
      case details.fetch("engine")
      when *MailDetails::PHPBB
        value = details.fetch("fields")["enable_smilies"]
        value == 1 unless value.nil?
      when "mybb18"
        value = details.fetch("fields")["smilieoff"]
        value == 0 unless value.nil?
      end
    end

    def initialize(db, engine)
      @db, @engine = db, engine
      if engine == "mybb18"
        @table, @key, @flag = "privatemessages", "pmid", "smilieoff"
        @integers = [@flag, "includesig", "receipt"]
        @text = []
      elsif MailDetails::PHPBB.include?(engine)
        @table, @key, @flag = "privmsgs", "msg_id", "enable_smilies"
        @integers = [@flag, "enable_bbcode", "enable_magic_url", "enable_sig"]
        @text = %w[bbcode_uid bbcode_bitfield]
      end
    end

    def supported? = !@table.nil?

    # The caller has just written these copies, verified the whole letter
    # identity and holds the destination transaction. Change every copy
    # together, preserving addressing, ownership, receipt and parser state.
    def apply(ids, enabled)
      return false unless supported? && schema? && ids_valid?(ids) && [true, false].include?(enabled)
      @db.require_transactional!([@table]) unless @transactional
      @transactional = true
      return false unless state(ids, enabled: false, lock: true)
      if enabled
        @db.query("UPDATE {prefix}#{@table} SET #{@flag}=#{native_value(true)} WHERE #{@key} IN (#{ids.join(',')})")
        raise Invalid, "Native letter smiley setting could not be verified" unless state(ids, enabled: true, lock: true)
      end
      true
    end

    def state(ids, enabled:, lock: false, receipt_neutral: true)
      integers = receipt_neutral ? @integers : (@integers || []).reject { |name| name == "receipt" }
      return false unless supported? && schema?(integers) && ids_valid?(ids)
      rows = @db.query(<<~SQL).rows
        SELECT #{[@key, *integers, *@text].join(',')} FROM {prefix}#{@table}
        WHERE #{@key} IN (#{ids.join(',')}) ORDER BY #{@key} #{"FOR UPDATE" if lock}
      SQL
      expected = [native_value(enabled)] + Array.new(integers.size - 1, 0) + Array.new(@text.size, "")
      rows == ids.sort.map { |id| [id, *expected] }
    end

    private

    def native_value(enabled) = @engine == "mybb18" ? (enabled ? 0 : 1) : (enabled ? 1 : 0)

    def ids_valid?(ids)
      ids.is_a?(Array) && ids.size.between?(1, MailItem::MAX_RECIPIENTS + 1) &&
        ids.uniq.size == ids.size && ids.all? { |id| MailItem.id?(id) } && (@engine == "mybb18" || ids.one?)
    end

    def schema?(integers = @integers)
      @types ||= @db.query(<<~SQL).rows.to_h
        SELECT COLUMN_NAME, DATA_TYPE FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{@table}'
      SQL
      [@key, *integers].all? { |key| INTEGER_TYPES.include?(@types[key]) } &&
        @text.all? { |key| TEXT_TYPES.include?(@types[key]) }
    end
  end
end
