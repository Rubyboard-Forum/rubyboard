module BoardMove
  class DiscussionLinks
    def initialize(source, issues)
      @source = source
      @issues = issues
      @pending = []
      @conflicts = Set.new
    end

    # A second move can contain addresses that are already served here.
    # Never let the incoming package extend or redirect a reserved source.
    def review(row)
      name = row["source"]
      return if name.nil? || name == @source
      DiscussionLink.validate!(row)
      @reserved ||= ImportReference.distinct.pluck(:source).to_set.merge(LegacyAlias.distinct.pluck(:source))
      @conflicts.add(name) if @reserved.include?(name)
    end

    def approval_input
      @conflicts.to_a.sort
    end

    def add(row)
      kind = DiscussionLink.validate!(row)
      if row.fetch("type") == "board_pin"
        ref = references("topic").find_by(original_id: row["topic"])
        raise Invalid, "Missing topic for board announcement" unless ref
        changed = Topic.where(id: ref.local_id, board_pin: false, pinned: true).update_all(board_pin: true)
        raise Invalid, "Invalid board announcement" unless changed == 1
        return
      end

      name = row.fetch("source", @source)
      if @conflicts.include?(name)
        @reported ||= Set.new
        if @reported.add?(name)
          @issues << { "kind" => "legacy_links", "id" => 0,
            "reason" => "Earlier addresses for #{name} already belong to this board. All existing links kept." }
        end
        return
      end
      @pending << { batch: @source, source: name, kind: kind, original_id: row["old_id"], local_id: row[kind] }
      flush if @pending.size >= 500
    end

    def flush
      @pending.group_by { |entry| entry[:kind] }.each do |kind, entries|
        ids = entries.flat_map { |entry| [entry[:local_id], entry[:original_id]] }
        mappings = references(kind).where(original_id: ids).pluck(:original_id, :local_id).to_h
        entries.each do |entry|
          local = mappings[entry[:local_id]]
          raise Invalid, "Old address points outside this move" unless local
          if entry[:source] == @source && mappings.key?(entry[:original_id])
            raise Invalid, "An old address overlaps the current ID map. Choose a different SOURCE"
          end
          entry[:local_id] = local
        end
      end
      LegacyAlias.insert_all!(@pending) if @pending.any?
      @pending.clear
    end

    def self.export(package)
      Topic.where(board_pin: true, id: Post.select(:topic_id)).find_each do |topic|
        package.add("board_pin", topic: topic.id)
      end
      # Check targets against the same set of posted discussions as the
      # body export. A withdrawn or empty discussion gets no new address.
      [ImportReference, LegacyAlias].each do |model|
        { "forum" => Forum, "topic" => Topic.where(id: Post.select(:topic_id)), "post" => Post }.each do |kind, scope|
          model.where(kind: kind).find_in_batches(batch_size: 500) do |rows|
            ids = rows.map(&:local_id)
            redirects = kind == "topic" ? TopicRedirect.where(old_id: ids).pluck(:old_id, :topic_id).to_h : {}
            present = scope.where(id: ids + redirects.values).pluck(:id).to_set
            rows.each do |ref|
              target = present.include?(ref.local_id) ? ref.local_id : redirects[ref.local_id]
              if present.include?(target)
                package.add("#{kind}_alias", source: ref.source, old_id: ref.original_id, **{ kind => target })
              else
                package.add("issue", kind: "#{kind}_alias", id: ref.original_id, reason: "Old address points to excluded content")
              end
            end
          end
        end
      end
    end

    private

    def references(kind) = ImportReference.where(source: @source, kind: kind)
  end
end
