require "date"
require_relative "native_catalog"
require_relative "protected_activity"

module BoardMove
  # Historic activity can be restored only as older, exact, unused keys in
  # a compatible native table. The authenticated snapshot is retained in full
  # regardless of whether any active rows could be installed.
  class NativeActivity < NativeCatalog
    attr_reader :restoration

    BATCH = 250
    private_constant :BATCH

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported native activity profile" unless ENGINES.include?(engine)
      super(ProtectedActivity, issue: issue)
      @db, @engine = db, engine
      @table, @key, @fields = if engine == "mybb18"
        ["stats", "dateline", ActivityRecord::TOTALS]
      elsif engine.start_with?("smf")
        ["log_activity", "date", ActivityRecord::DAILY]
      end
    end

    def apply(package, history:)
      @restoration = nil
      unless BoardMove.restore_activity?
        return super
      end
      raise Invalid, "Activity restoration is unavailable for this native profile" unless @table
      catalog = BoardMove.activity_catalog
      raise Invalid, "Choose ACTIVITY_CATALOG before restoring older activity" unless catalog
      verify_selection!(package, catalog)
      raise Invalid, "Native activity table is absent" unless complete_schema?
      @db.require_transactional!([@table])

      super
      archived = @approval_input
      # Native day boundaries depend on the source's local timezone and DST.
      # Reserve all of yesterday UTC as well as today's and future dates.
      # Approval stays stable for the entire UTC decision day.
      cutoff = Time.now.utc.to_date - 1
      epoch = Time.utc(cutoff.year, cutoff.month, cutoff.day).to_i
      counts = Hash.new(0)
      decisions = Digest::SHA256.new
      selected_rows(package, catalog).each_slice(BATCH) do |rows|
        eligible = rows.select do |row|
          key = ActivityRecord.native_key(row)
          result = eligibility(key, cutoff, epoch)
          if result
            counts[result] += 1
            decisions.update(JSON.generate([row["id"], result]))
            false
          else
            true
          end
        end
        install_batch(eligible, counts, decisions) if eligible.any?
      end
      counts.sort_by { |reason, _| reason.to_s }.each do |reason, count|
        next if reason == :inserted
        explanation = {
          uncertain: "invalid or ambiguous native dates retained privately",
          recent: "recent or future activity retained privately",
          same: "matching native activity left unchanged",
          conflict: "conflicting native activity left unchanged"
        }.fetch(reason)
        report("#{count} #{explanation}")
      end
      @restoration = { catalog: catalog, inserted: counts[:inserted], matched: counts[:same],
        conflicts: counts[:conflict], skipped: counts[:uncertain] + counts[:recent] }
      @approval_input = [archived, catalog, cutoff.iso8601, counts.sort_by { |reason, _| reason.to_s }, decisions.hexdigest]
    end

    private

    def mybb? = @engine == "mybb18"

    def capture?
      BoardMove.preserve_activity? && @table && complete_schema?
    end

    def complete_schema?
      unless @db.table_names.include?(@table)
        report("Native activity table is absent")
        return false
      end
      columns = @db.query("SHOW COLUMNS FROM {prefix}#{@table}").rows
      types = if mybb?
        @fields.to_h { |name| [name, /\Aint(?:\([0-9]+\))? unsigned\z/] }
      else
        @fields.to_h { |name| [name, /\Asmallint(?:\([0-9]+\))? unsigned\z/] }
          .merge("date" => /\Adate\z/, "hits" => /\Amediumint(?:\([0-9]+\))? unsigned\z/)
      end
      unless columns.map(&:first).sort == @fields.sort && columns.select { |column| column[3] == "PRI" }.map(&:first) == [@key] &&
          columns.all? { |name, type, nullable, *| nullable == "NO" && types.fetch(name).match?(type.downcase) }
        raise Invalid, "Unexpected native activity schema"
      end
      true
    end

    def source_rows(recheck: false)
      return enum_for(__method__, recheck: recheck) unless block_given?
      return if recheck && !complete_schema?
      selected = selected_columns
      last = nil
      ordinal = 0
      loop do
        # SQL may keep legacy invalid DATE values. Compare their lexical form
        # only when they cannot safely be used as a native DATE cursor.
        cursor = if mybb? || last.nil? || real_date?(last)
          @key
        else
          "CAST(date AS CHAR)"
        end
        where = last.nil? ? "" : " WHERE #{cursor}>#{key_literal(last)}"
        rows = @db.query("SELECT #{selected} FROM {prefix}#{@table}#{where} ORDER BY #{@key} LIMIT #{BATCH}").rows
        rows.each do |values|
          key = values.first
          row = ActivityRecord.validate!({ "type" => ProtectedActivity.type, "catalog" => PLACEHOLDER,
            "engine" => @engine, "kind" => mybb? ? "totals" : "daily", "id" => (ordinal += 1), "fields" => @fields.zip(values).to_h })
          raise Invalid, "Invalid native activity order" if last && key <= last
          last = key
          yield row
        end
        break if rows.size < BATCH
      end
    end

    def selected_rows(package, catalog)
      return enum_for(__method__, package, catalog) unless block_given?
      each_package_row(package) { |row| yield row if row["catalog"] == catalog }
    end

    def verify_selection!(package, catalog)
      sequence = ActivityRecord::Sequence.new
      present = false
      selected_rows(package, catalog).each do |row|
        ActivityRecord.validate!(row)
        engine = row.fetch("engine")
        compatible = mybb? ? engine == "mybb18" : %w[smf20 smf21].include?(engine)
        raise Invalid, "Selected activity catalog belongs to another native profile" unless compatible
        sequence.accept(row)
        present = true
      end
      sequence.finish!
      raise Invalid, "Selected activity catalog is missing" unless present
    end

    def selected_columns
      @fields.map { |name| name == "date" ? "CAST(date AS CHAR)" : name }.join(",")
    end

    def real_date?(value)
      year, month, day = value.split("-").map(&:to_i)
      year >= 1000 && Date.valid_date?(year, month, day, Date::GREGORIAN)
    end

    def eligibility(key, cutoff, epoch)
      if mybb?
        return :uncertain if key.zero?
        return :recent if key >= epoch
      else
        return :uncertain unless real_date?(key)
        return :recent if key >= cutoff.iso8601
      end
      nil
    end

    def key_literal(key)
      return key.to_s if key.is_a?(Integer) && key.between?(0, ActivityRecord::U32.end)
      raise Invalid, "Invalid native activity key" unless ActivityRecord.raw_date?(key)
      "'#{key}'"
    end

    def locked_rows(keys)
      literals = keys.map { |key| key_literal(key) }.join(",")
      @db.query("SELECT #{selected_columns} FROM {prefix}#{@table} WHERE #{@key} IN (#{literals}) ORDER BY #{@key} FOR UPDATE").rows.to_h do |values|
        [values.first, @fields.zip(values).to_h]
      end
    end

    def install_batch(rows, counts, decisions)
      keys = rows.map { |row| ActivityRecord.native_key(row) }
      before = locked_rows(keys)
      expected = before.dup
      rows.each do |row|
        key = ActivityRecord.native_key(row)
        requested = row.fetch("fields")
        previous = before[key]
        state = if previous
          previous == requested ? :same : :conflict
        else
          @db.insert(@table, requested)
          expected[key] = requested
          :inserted
        end
        counts[state] += 1
        decisions.update(JSON.generate([row["id"], state, previous]))
      end
      unless locked_rows(keys) == expected
        raise Invalid, "Native activity changed during restoration"
      end
    end
  end
end
