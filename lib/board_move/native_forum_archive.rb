require "digest"
require "json"
require_relative "native_member_fingerprints"
require_relative "native_discussion_links"
require_relative "native_forum_draft_binding"
require_relative "post_draft"

module BoardMove
  # Preserve privately authored work without creating a public discussion
  # or upload when the destination cannot represent the original. When it
  # can, an exact native draft binding protects the original and held files.
  class NativeForumArchive
    Destination = Data.define(:member, :signature, :expires, :id)
    private_constant :Destination
    UNAVAILABLE = "Draft account or destination changed. Review the original offline"
    FILE_UNAVAILABLE = "No matching private original for this draft attachment"
    LIVE_UNAVAILABLE = "Native draft changed, expired or disappeared. Protected original not returned"
    BINDING_FIELDS = %w[native_draft_id native_draft_digest].freeze
    private_constant :BINDING_FIELDS

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported draft archive" unless ENGINES.include?(engine)
      @db, @engine, @issue = db, engine, issue
      @members = NativeMemberFingerprints.new(db, engine)
      @destinations = NativeDiscussionLinks.new(db, engine, issue: issue)
      @native = NativeForumDraftBinding.new(db, engine)
      @drafts = {}
      @owners, @boards, @threads = {}, {}, {}
      @now = Time.now.to_i
    end

    def save(history, row, native: nil)
      owner, id, deadline = row.values_at("member", "id", "expires_at")
      if native
        digest = @native.fingerprint(row, native)
        raise Invalid, "Native forum draft could not be verified" unless digest
        row = row.merge("native_draft_id" => native, "native_draft_digest" => digest)
      end
      signature = identity(row)
      raise Invalid, "Draft destination could not be verified" unless signature
      history.save_draft(row: row, member: owner, signature: signature, expires: deadline)
      @drafts[id] = Destination.new(owner, signature, deadline, id)
      true
    end

    def save_file(history, row, bytes)
      parent = @drafts[row["draft"]]
      return @issue.call("draft_file", row["id"], FILE_UNAVAILABLE) unless parent
      if row["time"] > @now || (parent.expires && row["time"] >= parent.expires)
        return @issue.call("draft_file", row["id"], "Future or expired draft attachment omitted")
      end
      file = row.slice("type", "id", "draft", "name", "released", "time", "downloads")
      history.save_draft(row: file, bytes: bytes, member: parent.member, signature: parent.signature, expires: parent.expires)
      @issue.call("draft_file", row["id"], "Draft file retained in protected history for a private return")
      true
    end

    # Live rows have already passed the native adapter's scope and retention
    # rules. Reuse an unchanged native identifier for a bound original; assign
    # new package IDs above the live identifiers to archive-only drafts.
    def export(package, history, members:, forums:, topics:, parents:, live: {})
      represented = Set.new
      next_id = live.keys.max.to_i
      history.each_draft("draft") do |head, row, _|
        key = head.values_at("origin", "id")
        raise Invalid, "Duplicate protected forum draft" if @drafts.key?(key)
        excluded_time = HistoryRecord.expired?(head, @now) || row["time"] > @now
        member, forum, topic = row.values_at("member", "forum", "topic")
        included = members.include?(member) && forums.include?(forum) &&
          (topic.zero? || (topics.include?(topic) && parents[topic] == forum))
        signature = head.dig("data", "signature")
        unless included && signature == identity(row)
          @issue.call("draft", head["id"], UNAVAILABLE)
          next
        end

        if excluded_time
          # A still-unchanged native draft must not renew an authenticated
          # expired original when the native editor has a longer deadline.
          if (native_id = row["native_draft_id"]) && live[native_id]&.first == member &&
              @native.fingerprint(row, native_id) == row["native_draft_digest"]
            represented.add(native_id)
            live.delete(native_id)
          end
          @issue.call("draft", head["id"], "Expired or future private draft omitted")
          next
        end

        deadline = row["expires_at"]
        if (native_id = row["native_draft_id"])
          native = live[native_id]
          unless native && native.first == member && @native.fingerprint(row, native_id) == row["native_draft_digest"]
            @issue.call("draft", head["id"], LIVE_UNAVAILABLE)
            next
          end
          raise Invalid, "Repeated protected native draft binding" unless represented.add?(native_id)
          local_id = native_id
          deadline = [deadline, native.last].compact.min
        else
          local_id = (next_id += 1)
          raise Invalid, "Private draft identifier space exhausted" unless PostDraft.positive?(local_id)
        end
        @drafts[key] = Destination.new(member, signature, head["expires"], local_id)
        original = row.except("type", *BINDING_FIELDS).merge("id" => local_id)
        original["expires_at"] = deadline if deadline
        package.add("draft", **PostDraft.validate!(original))
      end

      # Native physical file IDs use a separate namespace and can coincide
      # with low archived IDs. SMF 2.0 has no native draft files; otherwise
      # reserve the high end of the portable signed 64-bit identifier space.
      index = 0
      history.each_draft("draft_file") do |head, row, bytes|
        parent = @drafts[[head["origin"], row.fetch("draft")]]
        unless parent && parent.member == head["member"] && parent.signature == head.dig("data", "signature") &&
            head["expires"] == parent.expires && row["time"] <= @now
          @issue.call("draft_file", head["id"], FILE_UNAVAILABLE)
          next
        end
        index += 1
        id = @engine == "smf20" ? index : 2**63 - index
        raise Invalid, "Private draft attachment identifier space exhausted" unless PostDraft.positive?(id)
        package.image("draft_file", bytes, id: id, draft: parent.id, name: row["name"], time: row["time"], released: false,
          downloads: FileDownloads.read(row))
      end
      represented
    end

    private

    # Bind each file to the exact draft as well as its current destinations.
    # A reused ID or a reply moved to another board must not inherit a file.
    def identity(row)
      member, board, topic = row.values_at("member", "forum", "topic")
      owner = @owners.fetch(member) { @owners[member] = @members.fetch([member])[member] }
      forum = @boards.fetch(board) { @boards[board] = @destinations.identities("forum", [board]).dig(board, 0) }
      thread = @threads.fetch(topic) { @threads[topic] = opening(topic) } if topic.positive?
      return unless owner && forum && (topic.zero? || (thread && thread.first == board))

      Digest::SHA256.hexdigest(JSON.generate([@engine, owner, forum, thread, row.sort]))
    end

    def opening(topic)
      if @engine.start_with?("smf")
        @db.query(<<~SQL).rows.first
          SELECT t.id_board,t.id_first_msg,m.id_member,m.poster_time
          FROM {prefix}topics t JOIN {prefix}messages m ON m.id_msg=t.id_first_msg
          WHERE t.id_topic=#{Integer(topic)} AND m.id_topic=t.id_topic AND m.id_board=t.id_board
        SQL
      elsif @engine == "mybb18"
        @db.query(<<~SQL).rows.first
          SELECT t.fid,t.firstpost,p.uid,p.dateline
          FROM {prefix}threads t JOIN {prefix}posts p ON p.pid=t.firstpost
          WHERE t.tid=#{Integer(topic)} AND p.tid=t.tid AND p.fid=t.fid AND t.visible=1 AND p.visible=1
        SQL
      else
        visibility = @engine == "phpbb30" ? "approved" : "visibility"
        @db.query(<<~SQL).rows.first
          SELECT t.forum_id,t.topic_first_post_id,p.poster_id,p.post_time
          FROM {prefix}topics t JOIN {prefix}posts p ON p.post_id=t.topic_first_post_id
          WHERE t.topic_id=#{Integer(topic)} AND p.topic_id=t.topic_id AND p.forum_id=t.forum_id
            AND t.topic_#{visibility}=1 AND p.post_#{visibility}=1
        SQL
      end
    end
  end
end
