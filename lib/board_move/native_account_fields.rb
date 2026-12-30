require_relative "account_fields"
require_relative "member_evidence"

module BoardMove
  # Only stock, explicitly named fields can enter the private record. Values
  # such as birthdays, alternate addresses and scores are never written back
  # to public native profiles. Only mapped reading preferences are applied.
  class NativeAccountFields
    MEDIA = (AccountFields::MYBB_MEDIA.values + ["user_options"]).freeze

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @table, @id = case engine
      when *AccountStanding::PHPBB then %w[users user_id]
      when *AccountStanding::SMF then %w[members id_member]
      when "mybb18" then %w[users uid]
      else raise Invalid, "Unsupported private account profile"
      end
      @unverified = {}
    end

    def unverified?(id) = @unverified.key?(id)

    def read(ids)
      return {} if ids.empty? || columns.empty?
      @context ||= AccountStanding.context(@db, @engine)
      records = {}
      ids.each_slice(250) do |page|
        list = page.map { |id| Integer(id) }.join(",")
        sql = "SELECT #{@id},#{selection} FROM {prefix}#{@table} WHERE #{@id} IN (#{list})"
        @db.query(sql).rows.each do |id, *cells|
          raise Invalid, "Ambiguous private account" if records.key?(id)
          values = {}
          columns.each_with_index do |key, index|
            valid, value = cells[index * 2, 2]
            if valid == 1 && AccountFields.scalar?(key, value)
              values[key] = value
            else
              @unverified[id] = true
            end
          end
          if unverified?(id)
            @issue.call("account_fields", id, "Unsupported account value omitted. Check the original account before issuing a claim")
          end
          next if values.empty?
          records[id] = AccountFields.validate!("engine" => @engine, "values" => values, "context" => @context)
        end
      end
      records
    end

    def apply(id, record, source_id: id)
      choices = AccountFields.reading(AccountFields.validate!(record))
      return if choices.empty?
      updates = {}
      supported = []
      if @engine == "mybb18"
        AccountFields::MYBB_MEDIA.each do |key, field|
          next unless choices.key?(key) && columns.include?(field)
          updates[field] = choices[key] ? 1 : 0
          supported << key
        end
      elsif columns.include?("user_options")
        supported = choices.keys & AccountFields::PHPBB_BITS.keys
      end
      if choices.any? { |key, visible| !visible && !supported.include?(key) }
        @issue.call("account_fields", source_id, "Destination cannot hide every requested media type. Check settings before enabling sign-in")
      end
      return if supported.empty?

      original = disabled_row(id)
      if columns.include?("user_options")
        bits = original.last
        raise Invalid, "Invalid destination reading settings" unless bits.is_a?(Integer) && bits >= 0
        supported.each do |key|
          mask = AccountFields::PHPBB_BITS.fetch(key)
          bits = choices[key] ? bits | mask : bits & ~mask
        end
        updates["user_options"] = bits
      end
      @db.update(@table, @id, id, updates)
      written = disabled_row(id)
      # Some source rows only express a subset of the four choices.
      expected = media_columns.zip(original.drop(1)).to_h.merge(updates)
      raise Invalid, "Destination reading choices did not persist" unless written == [original.first, *expected.values]
    end

    # Only called after the encrypted member record and the disabled owner
    # have both been verified. A changed native setting takes precedence.
    def recover(id, saved, current)
      original = AccountFields.parse(saved.fetch("account_fields"))
      baseline = saved.fetch("fields_written")
      written = baseline == "{}" ? nil : AccountFields.parse(baseline)
      return original if written&.fetch("values") == current&.fetch("values") && !unverified?(id)
      if written && current && !unverified?(id)
        before, after = written["values"], current["values"]
        changes = (before.keys | after.keys).select { |key| before.slice(key) != after.slice(key) }
        if (changes - MEDIA).empty? && portable_change?(changes, before, after)
          native = AccountFields.reading(current)
          edited = native.reject { |key, value| AccountFields.reading(written)[key] == value }
          choices = AccountFields.reading(original).merge(edited)
          return AccountFields.with_choices(original, choices)
        end
        if original["engine"] == @engine && (changes & MEDIA).empty?
          updated = original["values"].except(*changes).merge(after.slice(*changes))
          unless updated.empty?
            return original.merge("values" => updated, "context" => current["context"])
          end
        end
      end
      @issue.call("account_fields", id, "Changed native account fields. Using current settings and withholding the old copy")
      current
    end

    private

    def portable_change?(keys, before, after)
      keys.all? do |key|
        if key == "user_options"
          mask = AccountFields::PHPBB_BITS.values.sum
          before[key].is_a?(Integer) && after[key].is_a?(Integer) && before[key] >= 0 && after[key] >= 0 &&
            ((before[key] ^ after[key]) & ~mask).zero?
        else
          [0, 1].include?(before[key]) && [0, 1].include?(after[key])
        end
      end
    end

    def columns
      @columns ||= begin
        names = @db.query(<<~SQL).rows.flatten
          SELECT column_name FROM information_schema.columns
          WHERE table_schema=DATABASE() AND table_name='{prefix}#{@table}'
        SQL
        names.include?(@id) ? AccountFields.columns(@engine) & names : []
      end
    end

    def selection
      @selection ||= columns.map do |key|
        field = "`#{key}`"
        max = AccountFields::TEXT.include?(key) ? AccountFields::MAX_TEXT : 20
        valid = "(#{field} IS NULL OR OCTET_LENGTH(#{field})<=#{max})"
        "#{valid},CASE WHEN #{valid} THEN #{field} END"
      end.join(",")
    end

    def media_columns
      @media_columns ||= MEDIA & columns
    end

    def disabled_row(id)
      email, condition = @engine == "mybb18" ? ["email", "usergroup=7"] : ["user_email", "user_type=1"]
      rows = @db.query(<<~SQL).rows
        SELECT #{email},#{media_columns.join(",")} FROM {prefix}users
        WHERE #{@id}=#{Integer(id)} AND #{condition} FOR UPDATE
      SQL
      unless rows.one? && rows.first.first.is_a?(String) && MemberEvidence::PLACEHOLDER.match?(rows.first.first)
        raise Invalid, "Reading choices require a new disabled account"
      end
      rows.first
    end
  end
end
