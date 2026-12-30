require_relative "post_draft"
require_relative "native_forum_archive"

module BoardMove
  # The same numeric ID may denote a public post, an owner's draft and
  # an unsent message. Keep all three sets of relationships independent.
  class NativePostDrafts
    def initialize(db, engine, issue:)
      @engine = engine
      @adapter = PostDraft.adapter(db, engine)
      @issue = issue
      if BoardMove.preserve_drafts?
        @archive = NativeForumArchive.new(db, engine, issue: issue)
        @decisions = Digest::SHA256.new
      end
      @drafts = {}
      @file_ids = Set.new
      @time = Time.now.to_i
    end

    def export(package, members:, forums:, topics:, parents:, history: nil)
      return {} unless @adapter || @archive
      if @archive && history&.draft_records?("draft")
        live = {}
        each_live(members, forums, topics, parents, @issue) do |row|
          id = row.fetch("id")
          raise Invalid, "Duplicate forum draft" if live.key?(id)
          live[id] = row.values_at("member", "expires_at")
        end
        represented = @archive.export(package, history, members: members, forums: forums, topics: topics, parents: parents, live: live)
        each_live(members, forums, topics, parents, ->(*) {}) do |row|
          package.add("draft", **row) unless represented.include?(row.fetch("id"))
        end
        return live.transform_values(&:first)
      end
      # An absent draft head is not a valid parent for protected files.
      @archive&.export(package, history, members: members, forums: forums, topics: topics, parents: parents) if history
      owners = {}
      each_live(members, forums, topics, parents, @issue) do |row|
        id = row.fetch("id")
        raise Invalid, "Duplicate forum draft" if owners.key?(id)
        owners[id] = row.fetch("member")
        package.add("draft", **row)
      end
      owners
    end

    def register(row)
      if row["type"] == "draft_file"
        PostDraft.validate_file!(row)
        raise Invalid, "Duplicate draft file" unless @file_ids.add?(row["id"])
      else
        PostDraft.validate!(row)
        raise Invalid, "Duplicate forum draft" if @drafts.key?(row["id"])
        @drafts[row["id"]] = nil
      end
    end

    def files? = @file_ids.any?
    def archiving? = !@archive.nil?
    def approval_input = @decisions&.hexdigest

    def write(row, accounts:, topics:, forums:, parents:, history: nil)
      id = row.fetch("id")
      return @issue.call("draft", id, "destination has no stock draft storage") unless @adapter || @archive
      if row["time"] > @time || (row["expires_at"] && row["expires_at"] <= @time)
        return @issue.call("draft", id, "expired or future draft excluded")
      end
      raise Invalid, "Guest draft owner" if accounts.guest?("author" => row["member"])
      owner = accounts.ids.fetch(row["member"])
      forum = forums.fetch(row["forum"])
      topic = row["topic"]
      if topic.positive?
        raise Invalid, "Draft forum and topic do not match" unless parents.fetch(topic) == forum
        topic = topics.fetch(topic)
      end
      mapped = row.merge("forum" => forum, "topic" => topic, "member" => owner)
      native_allowed = true
      if @archive
        mapped, native_allowed = archive_deadline(mapped)
        unless mapped
          @decisions.update(JSON.generate([id, "expired"]))
          return
        end
      end
      presentation_result = nil
      if native_allowed && @adapter
        if @engine == "smf21"
          native = @adapter.write(mapped, issue: @issue, restore_presentation: !!(@archive && history&.prepared?))
          presentation_result = @adapter.presentation_result
        else
          native = @adapter.write(mapped, issue: @issue)
        end
      end
      if mapped["smf_presentation"] && !@archive
        @issue.call("draft", id, "native SMF draft presentation omitted without protected draft preservation")
      end
      if @archive
        @decisions.update(JSON.generate([id, mapped["expires_at"], native_allowed, !native.nil?, presentation_result]))
        @archive.save(history, mapped, native: native)
        @issue.call("draft", id, "Original forum draft retained privately for a protected return") unless native || @engine == "smf20"
      end
      return unless native
      raise Invalid, "Missing native draft identity" unless PostDraft.positive?(native)
      if row["expires_at"] && @engine != "smf21"
        @issue.call("draft", id, "destination does not enforce the original draft deadline")
      end
      @drafts[id] = { id: native, owner: owner, forum: forum, topic: topic }
    end

    def keep_file(row, bytes, history)
      raise Invalid, "Missing draft file parent" unless @drafts.key?(row.fetch("draft"))
      @archive.save_file(history, row, bytes)
    end

    def file_target(row)
      @drafts.fetch(row.fetch("draft")) { raise Invalid, "Missing draft file parent" }
    end

    private

    # Never install a live draft that the destination cannot expire by an
    # authenticated source deadline. SMF has a board-wide cutoff enforced
    # by its reader as well as scheduled cleanup; use the earlier deadline
    # for the protected original and any held files.
    def archive_deadline(row)
      source = row["expires_at"]
      local = @adapter.configured_deadline(row.fetch("time")) if @engine == "smf21"
      if local && local <= @time
        @issue.call("draft", row["id"], "Destination SMF retention already elapsed; private draft omitted")
        return [nil, false]
      end
      if source && (!local || source < local)
        @issue.call("draft", row["id"], "Destination cannot enforce the earlier original deadline; draft retained privately") if @adapter
        return [row, false]
      end
      if local && (!source || local < source)
        @issue.call("draft", row["id"], "Earlier destination SMF cutoff retained for the private original and its files")
        row = row.merge("expires_at" => local)
      end
      [row, true]
    end

    def each_live(members, forums, topics, parents, issue)
      return unless @adapter
      @adapter.read(members: members, forums: forums, topics: topics, issue: issue) do |row|
        PostDraft.validate!(row)
        if row["topic"].positive? && parents[row["topic"]] != row["forum"]
          issue.call("draft", row["id"], "draft topic belongs to another forum")
          next
        end
        yield row
      end
    end
  end
end
