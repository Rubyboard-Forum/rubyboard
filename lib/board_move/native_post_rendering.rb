require_relative "post_rendering"

module BoardMove
  # The fields describe how the source's native parser treated a post. The
  # destination writer can change only its smiley preference, independently
  # of the other parser flags. Original parser identifiers are evidence.
  class NativePostRendering
    BATCH = 250
    MAX_ID = 2**63 - 1
    PHPBB = %w[phpbb30 phpbb31 phpbb32 phpbb33].freeze
    SMF = %w[smf20 smf21].freeze
    INTEGER_TYPES = %w[tinyint smallint mediumint int bigint].freeze
    TEXT_TYPES = %w[char varchar binary varbinary tinytext text mediumtext longtext].freeze
    PHPBB_FLAGS = %w[enable_bbcode enable_smilies enable_magic_url].freeze
    PHPBB_METADATA = %w[bbcode_uid bbcode_bitfield].freeze

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported native post rendering profile" unless PHPBB.include?(engine) || SMF.include?(engine) || engine == "mybb18"
      @db, @engine, @issue = db, engine, issue
      @types = {}
      @transactional = []
    end

    def read(ids)
      records = {}
      fields = native_fields.select { |key| supported_field?(key) }
      malformed = native_fields.select { |key| types(post_table).key?(key) && !fields.include?(key) }
      ids.each_slice(BATCH) do |page|
        raise Invalid, "Invalid native post identifier" unless page.all? { |id| id?(id) }
        page = page.uniq
        page.each { |id| warn(id, "Malformed native parser column omitted") } unless malformed.empty?
        next if fields.empty?
        unless integer_column?(post_table, post_key) &&
            (!types(post_table).key?(visibility) || integer_column?(post_table, visibility))
          page.each { |id| warn(id, "Native parser flags unavailable on unverifiable post") }
          next
        end
        state = integer_column?(post_table, visibility) ? " AND #{visibility}=1" : ""
        rows = @db.query(<<~SQL).rows
          SELECT #{([post_key] + fields).join(',')} FROM {prefix}#{post_table}
          WHERE #{post_key} IN (#{page.join(',')}) #{state}
          ORDER BY #{post_key}
        SQL
        entries = rows.group_by(&:first)
        page.each do |id|
          matches = entries[id]
          unless matches&.one?
            warn(id, "Native parser flags unavailable on excluded or ambiguous post")
            next
          end
          _, *values = matches.first
          captured = {}
          fields.zip(values).each do |key, value|
            if PostRendering.valid_field?(key, value)
              captured[key] = value.is_a?(String) ? value.dup.force_encoding(Encoding::UTF_8) : value
            else
              warn(id, "Malformed native parser value omitted")
            end
          end
          records[id] = captured unless captured.empty?
        end
      end
      records
    end

    # Caller supplies a newly inserted published post inside the migration
    # transaction. Verify native storage before and after the single update.
    def write_smileys(id, enabled)
      unless id?(id) && (enabled == true || enabled == false)
        raise Invalid, "Invalid native smiley preference"
      end
      flag = smiley_field
      unless integer_columns?(post_table, [post_key, visibility, flag])
        warn(id, "Native smiley preference unavailable")
        return false
      end
      columns = [flag]
      if enabled && phpbb?
        columns |= %w[enable_bbcode enable_magic_url]
      elsif enabled && mybb?
        columns << "fid"
      end
      unless integer_columns?(post_table, columns) && (!enabled || !mybb? || mybb_forum_schema?)
        warn(id, "Native smiley preference cannot be enabled safely")
        return false
      end
      tables = [post_table]
      tables << "forums" if enabled && mybb?
      unchecked = tables - @transactional
      @db.require_transactional!(unchecked) unless unchecked.empty?
      @transactional |= unchecked
      rows = locked_post(id, columns)
      unless rows.one? && boolean_integer?(rows.first.first)
        warn(id, "Native destination post or smiley flag unavailable")
        return false
      end
      if enabled && !safe_enable?(rows.first)
        warn(id, "Native smiley preference cannot be enabled safely")
        return false
      end
      native = mybb? ? (enabled ? 0 : 1) : (enabled ? 1 : 0)
      @db.update(post_table, post_key, id, flag => native) if rows.first.first != native
      actual = locked_post(id, columns)
      unless actual == [[native, *rows.first.drop(1)]]
        raise Invalid, "Native smiley preference could not be verified"
      end
      true
    end

    private

    def phpbb? = PHPBB.include?(@engine)
    def smf? = SMF.include?(@engine)
    def mybb? = @engine == "mybb18"
    def post_table = smf? ? "messages" : "posts"
    def post_key = phpbb? ? "post_id" : smf? ? "id_msg" : "pid"
    def visibility = phpbb? ? (@engine == "phpbb30" ? "post_approved" : "post_visibility") : smf? ? "approved" : "visible"
    def smiley_field = phpbb? ? "enable_smilies" : smf? ? "smileys_enabled" : "smilieoff"
    def native_fields = phpbb? ? PHPBB_FLAGS + PHPBB_METADATA : [smiley_field]
    def warn(id, reason) = @issue.call("post_render", id, reason)
    def id?(value) = value.is_a?(Integer) && value.between?(1, MAX_ID)
    def boolean_integer?(value) = value.is_a?(Integer) && [0, 1].include?(value)

    def supported_field?(key)
      PHPBB_METADATA.include?(key) ? TEXT_TYPES.include?(types(post_table)[key]) : integer_column?(post_table, key)
    end

    def locked_post(id, columns)
      @db.query(<<~SQL).rows
        SELECT #{columns.join(',')} FROM {prefix}#{post_table}
        WHERE #{post_key}=#{id} AND #{visibility}=1 FOR UPDATE
      SQL
    end

    def safe_enable?(row)
      return row.drop(1) == [0, 0] if phpbb?
      return true if smf?
      forum = row[1]
      return false unless id?(forum)
      rows = @db.query(<<~SQL).rows
        SELECT type,linkto,allowhtml,allowmycode,allowsmilies FROM {prefix}forums
        WHERE fid=#{forum} FOR UPDATE
      SQL
      rows == [["f", "", 0, 0, 1]]
    end

    def mybb_forum_schema?
      integer_columns?("forums", %w[fid allowhtml allowmycode allowsmilies]) &&
        %w[type linkto].all? { |key| TEXT_TYPES.include?(types("forums")[key]) }
    end

    def types(table)
      @types[table] ||= @db.query(<<~SQL).rows.to_h
        SELECT COLUMN_NAME, DATA_TYPE FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
    end

    def integer_column?(table, key) = INTEGER_TYPES.include?(types(table)[key])
    def integer_columns?(table, keys) = keys.all? { |key| integer_column?(table, key) }
  end
end
