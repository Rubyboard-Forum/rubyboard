require_relative "native_catalog"
require_relative "protected_help"

module BoardMove
  # Native help tables can carry arbitrary HTML, language-pack placeholders,
  # and documents whose parent has disappeared. Preserve the exact catalog in
  # the private package. Only an explicit restore may add disabled plain text.
  class NativeHelp < NativeCatalog
    TABLES = {
      "section" => ["helpsections", "sid", %w[name description usetranslation enabled disporder]],
      "document" => ["helpdocs", "hid", %w[sid name description document usetranslation enabled disporder]]
    }.freeze
    BATCH = 24
    Entry = Struct.new(:section, :original, :disabled, :eligible)
    private_constant :TABLES, :BATCH, :Entry

    attr_reader :restoration

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported help recovery profile" unless ENGINES.include?(engine)
      super(ProtectedHelp, issue: issue)
      @db, @engine = db, engine
    end

    def apply(package, history:)
      @restoration = nil
      return super unless BoardMove.restore_help?
      raise Invalid, "Help restoration requires a MyBB 1.8 destination" unless @engine == "mybb18"
      catalog = BoardMove.help_catalog
      raise Invalid, "Choose HELP_CATALOG before restoring help" unless catalog
      verify_destination!
      super
      selected = {}
      each_package_row(package) do |row|
        next unless row["catalog"] == catalog
        fields = row.fetch("fields")
        selected[row.values_at("kind", "id")] = Entry.new(section_id(row), digest(fields),
          digest(fields.merge("enabled" => 0)), eligible?(row))
      end
      raise Invalid, "Selected MyBB help catalog is missing" if selected.empty?

      current = locked_index
      if selected.any? { |key, _| key.last == HelpRecord::MAX_ID && !current.key?(key) }
        report("MyBB help ID 65535 kept privately to avoid exhausting the native ID sequence")
      end
      blocked = conflicts(selected, current)
      counts = { catalog: catalog, inserted: 0, matched: 0, conflicts: 0, skipped: 0 }
      expected = current.dup
      inserts = {}
      selected.each do |key, entry|
        existing = current[key]
        if existing && equivalent?(entry, existing)
          counts[:matched] += 1
        elsif blocked.include?(entry.section)
          counts[:conflicts] += 1
        elsif entry.eligible && selected[["section", entry.section]]&.eligible
          inserts[key] = entry.original
          expected[key] = [entry.section, entry.disabled]
          counts[:inserted] += 1
        else
          counts[:skipped] += 1
        end
      end
      install(package, catalog, inserts) if inserts.any?
      raise Invalid, "Native MyBB help changed during restoration" unless locked_index == expected

      { conflicts: "entries in conflicting MyBB help sections left unchanged",
        skipped: "unsupported MyBB help entries kept in protected history" }.each do |key, explanation|
        report("#{counts[key]} #{explanation}") if counts[key].positive?
      end
      @restoration = counts.freeze
      @approval_input = [@approval_input, counts, digest(current), digest(expected)]
    end

    private

    def verify_destination!
      raise Invalid, "MyBB help tables are absent" unless complete_schema?
      @db.require_transactional!(TABLES.values.map(&:first))
      types = {
        "name" => /\Avarchar\(120\)\z/, "description" => /\Atext\z/, "document" => /\Atext\z/,
        "usetranslation" => /\Atinyint(?:\(1\))?\z/, "enabled" => /\Atinyint(?:\(1\))?\z/
      }
      TABLES.each_value do |table, key, _|
        columns = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows
        valid = columns.all? do |name, type, nullable, index, _, extra|
          types.fetch(name, /\Asmallint(?:\([0-9]+\))? unsigned\z/).match?(type.downcase) &&
            nullable == "NO" && (name == key ? index == "PRI" && extra == "auto_increment" : index == "" && extra == "")
        end
        raise Invalid, "Unexpected MyBB help destination schema" unless valid
      end
      triggers = @db.query("SELECT 1 FROM information_schema.triggers WHERE trigger_schema=DATABASE() " \
        "AND event_object_table IN ('{prefix}helpdocs','{prefix}helpsections') LIMIT 1").rows
      raise Invalid, "MyBB help tables with triggers cannot be restored" if triggers.any?
    end

    # MyBB shows names and descriptions directly in the ACP, even for
    # disabled pages. Never put markup, placeholders or control bytes there.
    # The installer reserves sections 1–2 and documents 1–7 (including the
    # special cookie document that interpolates the visitor's post code).
    def eligible?(row)
      fields = row.fetch("fields")
      # Explicitly inserting the final SMALLINT key exhausts AUTO_INCREMENT
      # even if the trial rolls back.
      row["id"].between?(row["kind"] == "section" ? 3 : 8, HelpRecord::MAX_ID - 1) &&
        fields["usetranslation"].zero? && [0, 1].include?(fields["enabled"]) &&
        !fields["name"].strip.empty? &&
        fields.values_at("name", "description", "document").compact.all? do |text|
          !text.match?(/[<>\[\]{}\\\x00-\x08\x0b\x0c\x0e-\x1f\u007f-\u009f]|&(?:#|[a-zA-Z0-9]+;)/)
        end
    end

    def section_id(row) = row["kind"] == "section" ? row["id"] : row["fields"]["sid"]
    def digest(hash)
      sha = Digest::SHA256.new
      hash.sort.each { |pair| sha.update(JSON.generate(pair)) }
      sha.hexdigest
    end

    def locked_index
      native_rows(lock: true).to_h do |row|
        [row.values_at("kind", "id"), [section_id(row), digest(row.fetch("fields"))]]
      end
    end

    def equivalent?(entry, existing)
      existing.last == entry.original || (entry.eligible && existing.last == entry.disabled)
    end

    # A missing section must not adopt a destination orphan. An existing
    # section with unrelated children must not gain any new children either.
    def conflicts(selected, current)
      blocked = Set.new
      current.each do |key, existing|
        entry = selected[key]
        section = existing.first
        if !entry || !equivalent?(entry, existing)
          blocked << section
          blocked << entry.section if entry
        elsif key.first == "document" && !current.key?(["section", section])
          blocked << section
        end
      end
      blocked
    end

    def install(package, catalog, inserts)
      each_package_row(package) do |row|
        next unless row["catalog"] == catalog
        original = inserts.delete(row.values_at("kind", "id"))
        next unless original
        HelpRecord.validate!(row)
        raise Invalid, "MyBB help changed during installation" unless digest(row["fields"]) == original
        table, key = TABLES.fetch(row["kind"])
        @db.insert(table, row["fields"].merge(key => row["id"], "enabled" => 0))
      end
      raise Invalid, "Missing MyBB help during installation" if inserts.any?
    end

    def capture?
      BoardMove.preserve_help? && @engine == "mybb18" && complete_schema?
    end

    def source_rows(recheck: false)
      return native_rows if recheck
      return enum_for(__method__) unless block_given?
      native_rows.each do |row|
        if row["language_pack"] && !@warned
          report("MyBB help uses language-pack fields. Keep the original language pack for manual review")
          @warned = true
        end
        yield row
      end
    end

    def complete_schema?
      names = TABLES.values.map(&:first)
      present = names & @db.table_names
      if present.empty?
        report("MyBB help tables are absent")
        return false
      end
      raise Invalid, "Incomplete MyBB help catalog tables" unless present.size == names.size
      TABLES.each_value do |table, key, fields|
        columns = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows
        unless columns.map(&:first).sort == ([key] + fields).sort &&
            columns.any? { |column| column[0] == key && column[3] == "PRI" }
          raise Invalid, "Unexpected MyBB help table structure"
        end
        invalid = @db.query("SELECT 1 FROM {prefix}#{table} WHERE #{key} IS NULL OR #{key}<1 OR #{key}>65535 LIMIT 1").rows.any?
        raise Invalid, "Invalid MyBB help identifier" if invalid
      end
      true
    end

    def native_rows(lock: false)
      return enum_for(__method__, lock: lock) unless block_given?
      TABLES.each do |kind, (table, key, fields)|
        last = 0
        loop do
          values = @db.query("SELECT #{([key] + fields).join(',')} FROM {prefix}#{table} WHERE #{key}>#{last} ORDER BY #{key} LIMIT #{BATCH}#{' FOR UPDATE' if lock}").rows
          break if values.empty?
          values.each do |id, *data|
            raise Invalid, "Invalid MyBB help cursor" unless id.is_a?(Integer) && id > last
            last = id
            row = { "type" => "help_record", "engine" => "mybb18", "catalog" => PLACEHOLDER, "kind" => kind,
              "id" => id, "fields" => fields.zip(data).to_h, "language_pack" => data.fetch(fields.index("usetranslation")) != 0 }
            yield HelpRecord.validate!(row)
          end
          break if values.size < BATCH
        end
      end
    end
  end
end
