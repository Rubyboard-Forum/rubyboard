module BoardMove
  # Restore every source draft independently. Two originals for one topic
  # must never compete for the editor's one autosave slot.
  class DraftArchive
    def initialize(source, issues)
      @refs = ImportReference.where(source: source)
      @drafts = {}
      @issues = issues
      @at = Time.current.to_i
      @decisions = Digest::SHA256.new
    end

    def review(row)
      PostDraft.validate!(row)
      @decisions.update(JSON.generate([row["id"], exclusion(row)]))
    end

    def approval_input = @decisions.hexdigest

    def add(row)
      id = row.fetch("id")
      raise Invalid, "Duplicate forum draft" if @drafts.key?(id)
      @drafts[id] = nil
      if (reason = exclusion(row))
        @issues << { "kind" => "draft", "id" => id, "reason" => reason }
        return
      end
      owner = local("author", row["member"])
      raise Invalid, "Invalid draft owner" unless ArchiveIdentity.where.not(status: "guest").exists?(member_id: owner)
      forum = local("forum", row["forum"])
      destination = if row.fetch("topic").zero?
        Forum.find(forum)
      else
        Topic.find_by!(id: local("topic", row["topic"]), forum_id: forum)
      end
      time = Time.at(row.fetch("time")).utc
      draft = Draft.create!(member_id: owner, destination: destination, imported: true, submission_key: SecureRandom.uuid,
        version: SecureRandom.hex(16), subject: row.fetch("subject"), body: row.fetch("body"), markup: row.fetch("markup"),
        poll_question: row["question"], poll_options: row["options"], poll_days: row["days"], smf_presentation: row["smf_presentation"],
        expires_at: row["expires_at"] && Time.at(row["expires_at"]).utc, created_at: time, updated_at: time)
      @drafts[id] = draft.id
      yield id, draft.id
    rescue ActiveRecord::RecordNotFound
      raise Invalid, "Draft destination does not match the forum and topic"
    end

    def files(package)
      seen = Set.new
      package.each do |row|
        next unless row["type"] == "draft_file"
        PostDraft.validate_file!(row)
        id = row.fetch("id")
        raise Invalid, "Duplicate draft file" unless seen.add?(id)
        bytes = package.bytes(row)
        parent = @drafts.fetch(row.fetch("draft")) { raise Invalid, "Missing original draft" }
        unless parent
          @issues << { "kind" => "draft_file", "id" => id, "reason" => "expired or future draft excluded" }
          next
        end
        draft = Draft.originals.find(parent)
        file = DraftFile.hold!(draft: draft, name: row["name"], bytes: bytes, created_at: Time.at(row["time"]).utc,
          download_count: FileDownloads.read(row))
        yield id, file.id
      end
    end

    def self.export(package)
      included = Set.new
      available = Draft.available
      omissions = Hash.new(0)
      available.includes(:destination).find_in_batches(batch_size: 25) do |batch|
        # Imported attachments and private editor photos have different
        # release rules. Never turn a private paste into a native upload.
        photos = DraftPhoto.where(draft_id: batch.map(&:id)).pluck(:draft_id, :id).group_by(&:first)
        batch.each do |draft|
          ids = photos.fetch(draft.id, []).map(&:last)
          body = DraftPhoto.rewrite(draft.body, draft.markup, ids.index_with(nil))
          context = draft.reply_context || {}
          omissions["draft_photo"] += ids.size
          omissions["draft_reply"] += 1 if context["reply_to_id"]
          omissions["draft_quote"] += context.fetch("quote_ids", []).size
          if !draft.imported? && body.blank? && draft.subject.blank? && !PollFields.new(draft).present?
            omissions["empty_draft"] += 1
            next
          end
          topic = draft.destination_type == "Topic"
          if !draft.destination || (topic && !draft.destination.posts.exists?)
            next package.add("issue", kind: "draft", id: draft.id, reason: "destination unavailable")
          end
          fields = { "id" => draft.id, "member" => draft.member_id, "topic" => topic ? draft.destination_id : 0,
            "forum" => topic ? draft.destination.forum_id : draft.destination_id, "time" => draft.updated_at.to_i,
            "subject" => draft.subject, "body" => body, "markup" => draft.markup, "question" => draft.poll_question,
            "options" => draft.poll_options, "days" => draft.poll_days, "expires_at" => draft.expires_at&.to_i,
            "smf_presentation" => draft.smf_presentation }.compact
          package.add("draft", **PostDraft.validate!(fields))
          included << draft.id if draft.imported?
        end
      end
      omissions["pending_photo"] = DraftPhoto.where(post_review_id: PostReview.pending.select(:id)).count
      report_omissions(package, omissions)
      DraftFile.where(draft_id: available.select(:id)).find_each(batch_size: 1) do |file|
        unless included.include?(file.draft_id)
          next package.add("issue", kind: "draft_file", id: file.id, reason: "original draft unavailable")
        end
        fields = { "id" => file.id, "draft" => file.draft_id, "time" => file.created_at.to_i,
          "name" => file.name, "released" => file.released_at.present?, "downloads" => file.download_count }
        PostDraft.validate_file!(fields)
        unless DraftFile.display_name(file.name) == file.name
          raise Invalid, "Invalid stored draft filename"
        end
        package.image("draft_file", file.verified_bytes, **fields)
      rescue ActiveRecord::Encryption::Errors::Base
        raise DraftFile::Invalid, "Draft file failed verification"
      end
    end

    def self.report_omissions(package, counts)
      labels = { "draft_photo" => "private draft photo", "pending_photo" => "photo awaiting approval",
        "draft_reply" => "draft reply link", "draft_quote" => "uninserted quote",
        "empty_draft" => "draft with no portable text or poll" }
      plurals = { "pending_photo" => "photos awaiting approval", "empty_draft" => "drafts with no portable text or poll" }
      counts.each do |kind, count|
        next if count.zero?
        description = labels.fetch(kind)
        description = plurals.fetch(kind, "#{description}s") if count > 1
        package.add("issue", kind: kind, id: 0, reason: "#{count} #{description} omitted. Keep the source backup.")
      end
    end
    private_class_method :report_omissions

    private

    def local(kind, id)
      @refs.find_by!(kind: kind, original_id: id).local_id
    end

    def exclusion(row)
      return "future save date" if row["time"] > @at
      "expired at source" if row["expires_at"] && row["expires_at"] <= @at
    end
  end
end
