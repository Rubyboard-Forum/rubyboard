module BoardMove
  class DraftFileReview < PrivateFileReview
    def initialize(source)
      super(source, kind: "draft_file")
      @parents = ImportReference.where(source: source, kind: "draft")
    end

    def each
      ids = DraftFile.where(draft_id: retained_drafts.select(:id)).select(:id)
      @refs.where(local_id: ids).find_in_batches(batch_size: 100) do |batch|
        files = DraftFile.where(id: batch.map(&:local_id)).select(:id, :byte_size, :sha256, :released_at).index_by(&:id)
        batch.each { |ref| yield summary(ref, files.fetch(ref.local_id)) }
      end
    end

    def review(original_id, action:, apply: nil)
      release = release_requested?(action)
      ApplicationRecord.transaction do
        receipt = MoveReceipt.lock.find_by!(source: @source)
        ref = @refs.lock.find_by!(original_id: Integer(original_id.to_s, 10))
        file = DraftFile.lock.find(ref.local_id)
        draft = Draft.originals.available.lock.find(file.draft_id)
        parent = @parents.lock.find_by!(local_id: draft.id)
        Member.where(closed_at: nil).lock.find(draft.member_id)
        forum = destination_forum(draft)
        raise Invalid, "File already in requested state" unless release == file.released_at.nil?

        verify_release!(file) if release
        input = [@source, receipt.checksum, action, ref.original_id, file.id, file.lock_version, file.review_generation,
          file.sha256, file.name, file.comment, file.byte_size, parent.original_id, draft.id, draft.version,
          draft.updated_at.to_f, draft.member_id, draft.destination_type, draft.destination_id, forum.id, draft.expires_at&.to_f]
        digest = Digest::SHA256.hexdigest(JSON.generate(input))
        if apply
          raise Invalid, "Review changed. Run a fresh trial." unless apply == digest && (draft.expires_at.nil? || draft.expires_at > Time.current)
          file.update!(released_at: release ? Time.current : nil)
        end
        result = summary(ref, file).merge(action: action, applied: !!apply)
        apply ? result : result.merge(approval: digest)
      end
    rescue ActiveRecord::RecordNotFound, ArgumentError
      raise Invalid, "Choose a retained draft file from this source"
    end

    private

    def retained_drafts
      scope = Draft.originals.available.where(id: @parents.select(:local_id), member_id: Member.where(closed_at: nil).select(:id))
      scope.where(destination_type: "Forum", destination_id: Forum.select(:id))
        .or(scope.where(destination_type: "Topic", destination_id: Topic.where(forum_id: Forum.select(:id)).select(:id)))
    end

    def destination_forum(draft)
      case draft.destination_type
      when "Forum" then Forum.lock.find(draft.destination_id)
      when "Topic" then Forum.lock.find(Topic.lock.find(draft.destination_id).forum_id)
      else raise Invalid, "Draft destination is unavailable"
      end
    end
  end
end
