require_relative "native_member_fingerprints"

module BoardMove
  # Unsupported titles and decorations follow the protected archive.
  # A native edit or a reused member ID must always win on the next read.
  class NativeRankHistory
    def initialize(db, engine, history, issue)
      @engine, @history, @issue = engine, history, issue
      @fingerprints = NativeMemberFingerprints.new(db, engine)
    end

    def save(source, current, ids, installed, assigned)
      personal = personal_ids(current)
      retained = {}
      source.definitions.each do |id, original|
        native = installed[id]
        if native && personal?(original)
          native = personal[original["label"]]
        end
        actual = native && current.definitions[native]
        next if actual && values(original) == values(actual)
        unless @history.prepared?
          @issue.call("rank", id, "Some rank fields remain only in the transfer. Prepare history to retain them")
          next
        end
        save_definition(original, actual)
        retained[id] = true
      end
      missing = source.holders.reject { |member, _| assigned.key?(member) }
      assigned.each do |member, rank|
        native = current.holders[ids.fetch(member)]
        unless native && current.definitions.fetch(native)["label"] == source.definitions.fetch(rank)["label"]
          raise Invalid, "Rank assignment failed read-back"
        end
      end
      return if missing.empty? || !@history.prepared?

      owners = @fingerprints.fetch(missing.keys.map { |member| ids.fetch(member) })
      missing.each do |member, rank|
        native = ids.fetch(member)
        if current.holders[native]
          @issue.call("rank", member, "Kept an existing native title instead of assigning an older one")
          next
        end
        unless retained[rank]
          original = source.definitions.fetch(rank)
          key = personal?(original) ? personal[original["label"]] : installed.fetch(rank)
          save_definition(original, current.definitions[key])
          retained[rank] = true
        end
        @history.save_rank(rank, { "owner" => owners.fetch(native) }, member: native)
      end
    end

    def restore(catalog, members)
      personal = personal_ids(catalog)
      next_id = 1
      mapped = {}
      pending = []
      @history.rank_records.each do |record|
        key = record.values_at("origin", "id")
        data = record.fetch("data")
        if record["member"]
          pending << [record.fetch("member"), key, data.fetch("owner")]
          next
        end

        original = decode(data.fetch("source"))
        raise Invalid, "Duplicate protected rank" if mapped.key?(key) || original["id"] != key.last
        if data["baseline"]
          baseline = decode(data["baseline"])
          id = personal?(baseline) ? personal[baseline["label"]] : baseline["id"]
          current = catalog.definitions[id]
          unless current && values(current) == values(baseline)
            @issue.call("rank", key.last, "Native rank changed or disappeared. Older rank withheld")
            next
          end
          catalog.definitions[id] = original.merge("id" => id)
        else
          next_id += 1 while catalog.definitions.key?(next_id)
          id = next_id
          catalog.add(original.merge("id" => id))
        end
        mapped[key] = id
      end
      owners = @fingerprints.fetch(pending.map(&:first).select { |id| members.include?(id) })
      pending.each do |member, key, fingerprint|
        if mapped[key] && owners[member] == fingerprint && !catalog.holders.key?(member)
          catalog.assign(member, mapped.fetch(key))
        else
          @issue.call("rank", member, "Current account or title differs. Older title withheld")
        end
      end
    end

    private

    def decode(text)
      RankRecord.validate!(JSON.parse(text, max_nesting: 2, allow_duplicate_key: false))
    rescue JSON::ParserError
      raise Invalid, "Unreadable rank history"
    end

    def save_definition(original, current)
      @history.save_rank(original.fetch("id"), {
        "source" => JSON.generate(original), "baseline" => current && JSON.generate(current) })
    end

    def personal?(fields) = !@engine.start_with?("phpbb") && fields["minimum"].nil?

    def personal_ids(catalog)
      catalog.definitions.values.select { |fields| personal?(fields) }.to_h { |fields| fields.values_at("label", "id") }
    end

    def values(fields) = fields.except("id")
  end
end
