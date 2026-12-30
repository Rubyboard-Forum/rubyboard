require "digest"
require "json"
require "set"
require_relative "native_member_fingerprints"
require_relative "builtin_profile"

module BoardMove
  # Archived values never participate in native profile rendering. A later
  # change to the owner, definition or a value in the same native field
  # takes precedence over the sealed fallback.
  class NativeProfileRecovery
    BATCH = 250
    UNVERIFIED = Digest::SHA256.hexdigest("unverified native profile definition").freeze
    # Include the additional escape pass when the original JSON becomes a
    # string in the authenticated history envelope.
    MAX_ENVELOPE_DATA = 580 * 1024

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @fingerprints = NativeMemberFingerprints.new(db, engine)
      @owners = {}
      @columns = {}
      @builtin = BuiltinProfile.new(db, engine)
    end

    def self.family(engine) = engine.delete("0-9")
    def self.key(fields) = [fields.fetch("member"), fields.fetch("engine"), fields.fetch("field").downcase]

    def store(history, fields, member:)
      id = fields.fetch("member")
      unless history&.prepared?
        @issue.call("profile", id, "Unrestored profile value requires protected history for return")
        return nil
      end
      original = JSON.generate(fields.merge("member" => member))
      baseline = definition(fields)
      if same_family?(fields) && occupied([fields.merge("member" => member)]).include?([member, fields.fetch("field").downcase])
        # A conflicting existing native value is authoritative even if a
        # future owner clears it. Retain the evidence sealed for review.
        baseline = UNVERIFIED
      end
      owner = @owners.fetch(member) { @owners[member] = @fingerprints.fetch([member]).fetch(member) }
      if JSON.generate({ "owner" => owner, "original" => original, "baseline" => baseline }).bytesize > MAX_ENVELOPE_DATA
        @issue.call("profile", id, "Unrestored profile value exceeds the protected archive limit")
        return nil
      end
      history.save_profile(member, owner: owner, original: original, baseline: baseline)
      @issue.call("profile", id, "Unrestored profile value held in protected history")
      [true, baseline]
    end

    def export(package, saved:, members:)
      seen = Set.new
      saved.each_slice(BATCH) do |batch|
        entries = []
        batch.each do |row|
          fields = archived_fields(row)
          id = fields.fetch("member")
          raise Invalid, "Repeated protected profile field" unless seen.add?(self.class.key(fields))
          unless members.include?(id)
            review(id, "Protected profile owner excluded")
            next
          end
          entries << [row.fetch("data"), fields]
        end
        owners = @fingerprints.fetch(entries.map { |_, fields| fields.fetch("member") }.uniq)
        candidates = entries.reject do |data, fields|
          id = fields.fetch("member")
          next false if owners[id] == data.fetch("owner") && owners.key?(id)
          review(id, "Native profile owner changed; protected value omitted")
          true
        end
        live = occupied(candidates.map(&:last).select { |fields| same_family?(fields) })
        candidates.each do |data, fields|
          id = fields.fetch("member")
          native_key = [id, fields.fetch("field").downcase]
          if same_family?(fields)
            current = definition(fields)
            unless current != UNVERIFIED && current == data.fetch("baseline") && !live.include?(native_key)
              review(id, "Native profile field changed or has a value; protected value omitted")
              next
            end
          end
          package.add("profile_archive", **fields.merge("personal" => false))
        end
      end
    end

    private

    def review(id, reason) = @issue.call("profile", id, reason)
    def same_family?(fields) = self.class.family(fields.fetch("engine")) == self.class.family(@engine)
    def smf? = @engine.start_with?("smf")
    def mybb? = @engine == "mybb18"

    def archived_fields(row)
      data = row.fetch("data")
      fields = JSON.parse(data.fetch("original"))
      unless row["kind"] == "profile_archive" && row["engine"] == @engine &&
          fields.is_a?(Hash) && fields.keys.sort == ProfileRecord::KEYS.sort && fields["member"] == row["member"]
        raise Invalid, "Mismatched protected profile field"
      end
      ProfileRecord.validate!(fields)
    rescue JSON::ParserError, KeyError
      raise Invalid, "Unreadable protected profile field"
    end

    def definition(fields)
      return nil unless same_family?(fields)
      key = fields.fetch("field").downcase
      if BuiltinProfile.builtin?(key)
        native = @builtin.baseline(fields)
        related = @builtin.alias_key(fields)
        custom = custom_definition(related) if related
        return UNVERIFIED if native == UNVERIFIED || custom == UNVERIFIED
        storage = alias_storage(related) if related
        return Digest::SHA256.hexdigest(JSON.generate([native, related, custom, storage]))
      end
      custom_definition(key)
    end

    def alias_storage(key)
      if smf?
        columns("themes").slice("id_member", "id_theme", "variable", "value").sort
      else
        storage_columns["pf_#{key}"]
      end
    end

    def custom_definition(key)
      key = key.sub(/\Atheme_\d+_/, "") if smf?
      @definitions ||= definitions
      return UNVERIFIED if @definitions == UNVERIFIED
      @definitions[key]
    end

    # Keep a canonical snapshot of known native definition metadata. The
    # baseline is separate from the original field fingerprint because a
    # destination may already have an incompatible definition. Preserve
    # that historical mismatch only while the destination state is stable.
    def definitions
      table, key = if smf?
        ["custom_fields", "col_name"]
      elsif mybb?
        ["profilefields", "fid"]
      else
        ["profile_fields", "field_ident"]
      end
      return {} unless @db.table_names.include?(table)
      return UNVERIFIED unless columns(table).key?(key)
      rows = table_rows(table)
      grouped = rows.group_by { |row| definition_key(row[key]) }
      grouped.delete(nil)
      if !smf? && !mybb?
        translations = related_rows("profile_lang", "field_id")
        options = related_rows("profile_fields_lang", "field_id")
        languages = related_rows("lang", "lang_id")
      end
      grouped.to_h do |field, matches|
        if matches.size != 1
          [field, UNVERIFIED]
        else
          row = matches.first
          parts = [row]
          if !smf? && !mybb?
            id = row["field_id"]
            if !id || [translations, options, languages].include?(UNVERIFIED)
              next [field, UNVERIFIED]
            end
            localized = translations.fetch(id, [])
            choices = options.fetch(id, [])
            languages_used = (localized + choices).filter_map { |entry| entry["lang_id"] }.uniq.sort
            parts += [localized, choices, languages_used.flat_map { |language| languages.fetch(language, []) }]
          end
          unless smf?
            native_field = mybb? ? field : "pf_#{field}"
            parts << storage_columns[native_field]&.last
          end
          [field, Digest::SHA256.hexdigest(JSON.generate(parts))]
        end
      end
    end

    def definition_key(value)
      if smf?
        return unless value.is_a?(String) && value.valid_encoding?
        # Derive exactly the same encoded/hashed key used by the stock
        # SMF field reader, including unusual legacy names.
        @smf_adapter ||= ProfileRecord.adapter(@db, @engine)
        @smf_adapter.field_key(value, 1).downcase
      elsif mybb?
        "fid#{value}" if value.is_a?(Integer) && value.between?(1, 65_535)
      elsif value.is_a?(String) && value.valid_encoding? && /\A[a-zA-Z0-9_]{1,128}\z/.match?(value)
        value.downcase
      end
    end

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h do |name, *spec|
        SELECT column_name,data_type,column_type,character_maximum_length,character_set_name,collation_name,is_nullable,column_default
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' ORDER BY ordinal_position
      SQL
        [name, spec]
      end
    end

    def table_rows(table)
      names = columns(table).keys
      @db.query("SELECT * FROM {prefix}#{table}").rows.map do |tuple|
        raise Invalid, "Invalid native profile definition shape" unless tuple.size == names.size
        names.zip(tuple.map { |value| value.is_a?(String) && !value.valid_encoding? ? { "bytes" => value.unpack1("H*") } : value }).to_h
      end.sort_by { |row| JSON.generate(row) }
    rescue JSON::GeneratorError
      raise Invalid, "Invalid native profile definition encoding"
    end

    def related_rows(table, key)
      return {} unless @db.table_names.include?(table)
      return UNVERIFIED unless columns(table).key?(key)
      table_rows(table).group_by { |row| row[key] }
    end

    def storage_columns
      @storage_columns ||= columns(mybb? ? "userfields" : "profile_fields_data").to_h do |name, spec|
        [name.downcase, [name, spec]]
      end
    end

    # Check physical nonempty values, even ones the live adapter could not
    # export because their metadata, encoding or type was malformed. No
    # value bytes are read here. This keeps a newer native choice authoritative.
    def occupied(fields)
      builtins, custom = fields.partition { |fields| BuiltinProfile.builtin?(fields.fetch("field")) }
      related = builtins.filter_map do |fields|
        key = @builtin.alias_key(fields)
        [fields.fetch("member"), fields.fetch("field"), key] if key
      end
      aliases = related.map { |member, _, key| { "member" => member, "field" => key } }
      occupied = custom_occupied(custom + aliases)
      related.each do |member, key, native|
        occupied.add([member, key]) if occupied.include?([member, native])
      end
      occupied | @builtin.occupied(builtins)
    end

    def custom_occupied(fields)
      occupied = Set.new
      return occupied if fields.empty?
      if smf?
        return occupied unless @db.table_names.include?("themes")
        needed = %w[id_member id_theme variable value]
        return fields.map { |row| [row["member"], row["field"].downcase] }.to_set unless (needed - columns("themes").keys).empty?
        @smf_adapter ||= ProfileRecord.adapter(@db, @engine)
        fields.map { |row| row["member"] }.uniq.each_slice(BATCH) do |ids|
          @db.query(<<~SQL).rows.each do |member, theme, key|
            SELECT id_member,id_theme,variable FROM {prefix}themes
            WHERE id_member IN (#{ids.map { |id| Integer(id) }.join(',')}) AND OCTET_LENGTH(value)>0
          SQL
            next unless key.is_a?(String) && key.valid_encoding?
            occupied.add([member, @smf_adapter.field_key(key, theme).downcase])
          end
        end
      else
        table, owner = mybb? ? %w[userfields ufid] : %w[profile_fields_data user_id]
        return occupied unless @db.table_names.include?(table)
        return fields.map { |row| [row["member"], row["field"].downcase] }.to_set unless columns(table).key?(owner)
        fields.group_by { |row| row["field"].downcase }.each do |field, rows|
          native_field = mybb? ? field : "pf_#{field}"
          name = storage_columns.dig(native_field, 0)
          next unless name && /\A[a-zA-Z0-9_]+\z/.match?(name)
          rows.map { |row| row["member"] }.uniq.each_slice(BATCH) do |ids|
            @db.query(<<~SQL).rows.each { |(member)| occupied.add([member, field]) }
              SELECT #{owner} FROM {prefix}#{table}
              WHERE #{owner} IN (#{ids.map { |id| Integer(id) }.join(',')}) AND OCTET_LENGTH(`#{name}`)>0
            SQL
          end
        end
      end
      occupied
    end
  end
end
