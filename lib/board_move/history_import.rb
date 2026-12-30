module BoardMove
  class HistoryImport
    def initialize(source)
      @source = source
      @accepted_origins = {}
      @links = ImportReference.where(source: source)
    end

    def review(row)
      origin = row.fetch("origin")
      unless @accepted_origins.key?(origin)
        raise Invalid, "Protected history already imported under another source" if ImportedHistory.exists?(origin: origin) || MemberNote.exists?(origin: origin)
        @accepted_origins[origin] = true
      end
      return unless row.key?("expires")
      @decisions ||= Digest::SHA256.new
      @decisions.update(JSON.generate([row["origin"], row["table"], row["id"], expired?(row)]))
    end

    def approval_input = @decisions&.hexdigest

    def add(row, issues:)
      HistoryRecord.validate!(row)
      if expired?(row)
        issues << { "kind" => "history", "id" => row["id"], "reason" => "historical evidence expired before import" }
        return
      end
      attrs = {
        source: @source, origin: row.fetch("origin"), engine: row.fetch("engine"), kind: row.fetch("kind"),
        original_table: row.fetch("table"), original_id: row.fetch("id"), payload: JSON.generate(row),
        occurred_at: (Time.at(row["time"]).utc if row["time"].positive?),
        expires_at: (Time.at(row["expires"]).utc if row["expires"])
      }
      if ["report", ReportReopening::TOMBSTONE].include?(row["kind"]) && row["data"].key?("reopened_from")
        attrs[:reopened_report_key] = row.dig("data", "reopened_from")
        attrs[:reopened_predecessor_key] = row.dig("data", "reopened_predecessor")
      end
      row.slice(*HistoryRecord::LINKS).each do |key, id|
        kind = %w[actor member].include?(key) ? "author" : key
        local = @links.where(kind: kind, original_id: id).pick(:local_id)
        next unless local
        next if kind == "author" && ArchiveIdentity.exists?(member_id: local, status: "guest")
        attrs["#{key}_id"] = local
      end
      if row["kind"] == MemberVisibility::KIND
        member = attrs["member_id"]
        unless member && ArchiveIdentity.where.not(status: "guest").exists?(member_id: member)
          raise Invalid, "Missing visibility archive owner"
        end
        @visibility_owners ||= ImportedHistory.where(kind: row["kind"]).pluck(:member_id).to_set
        raise Invalid, "Duplicate visibility archive for member" unless @visibility_owners.add?(member)
      end
      if MemberNotes::KINDS.include?(row["kind"])
        return MemberNote.import!(row, attrs["member_id"], @source)
      end
      if row["kind"] == SmfHistoryDetails::BOARD_READ && row["post"] && attrs["forum_id"] && attrs["post_id"]
        forum = attrs["forum_id"]
        @board_frontiers ||= {}
        frontier = @board_frontiers.fetch(forum) do
          posts = Post.joins(:topic).where(topics: { forum_id: forum })
          pairs = @links.where(kind: "post", local_id: posts.select(:id)).pluck(:original_id, :local_id)
          @board_frontiers[forum] = SmfHistoryDetails::Frontier.new(pairs.size == posts.count ? pairs : [])
        end
        attrs["post_id"] = frontier.through(row["post"])&.last
      end
      if row["engine"] == "rubyboard" && row["kind"] == "revision" && attrs["post_id"]
        post = Post.find(attrs["post_id"])
        if attrs["member_id"] && post.member_id == attrs["member_id"]
          stamp = attrs.fetch(:occurred_at)
          post.update_column(:last_edited_at, stamp) if !post.last_edited_at || post.last_edited_at < stamp
        else
          # Preserve the source's subject for offline reconciliation. Both
          # member views require the subject and current post author to agree.
          issues << { "kind" => "history", "id" => row["id"], "reason" => "unconfirmed revision author, held privately" }
        end
      end
      # Both normal and staged imports write the entire history stream in
      # one transaction. File parts never become downloadable attachments.
      if row["kind"] == HiddenFile::HEAD || row["kind"] == HiddenFile::PART
        attrs[:pending_file] = row["data"].fetch("parent_kind") == "pending"
        if row["kind"] == HiddenFile::HEAD
          attrs[:byte_size] = row["data"].fetch("size")
          MediaBudget.check!(attrs[:byte_size])
        end
      end
      ImportedHistory.create!(attrs)
    end

    private

    def expired?(row)
      HistoryRecord.expired?(row, @reference_time ||= Time.current.to_i)
    end
  end
end
