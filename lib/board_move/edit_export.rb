module BoardMove
  class EditExport
    def initialize(package)
      @package = package
    end

    def write
      visible = Post.select(:id)
      HistoricalPostEdit.where(post_id: visible).preload(:post).find_each do |edit|
        write_edit(edit.post, time: edit.edited_at, count: edit.edit_count, editor: edit.editor_id, reason: edit.reason)
      end
      # Previous versions travel separately in the protected history.
      # Selecting metadata only avoids even decrypting their body snapshots.
      PostRevision.where(post_id: visible).select(:id, :post_id, :created_at, :editor_id).preload(:post).find_each do |edit|
        write_edit(edit.post, time: edit.created_at, count: 1, editor: edit.editor_id)
      end
    end

    private

    def write_edit(post, time:, count:, editor:, reason: nil)
      unless time && time.to_i.between?([post.created_at.to_i, 1].max, EditRecord::TIME_MAX)
        return issue("edit", post.id, "invalid edit timestamp; omitted")
      end

      row = { post: post.id, time: time.to_i, count: count }
      if verified_editor?(editor)
        row[:editor] = editor
      else
        issue("edit_editor", post.id, "editor identity not verifiable; omitted")
      end
      if reason.present?
        if EditRecord.valid_reason?(reason)
          row[:reason] = reason
        else
          issue("edit_reason", post.id, "invalid edit reason; omitted")
        end
      end
      @package.add("edit", **row)
    end

    def verified_editor?(id)
      id && Member.exists?(id) && !ArchiveIdentity.exists?(member_id: id, status: "guest") &&
        !ImportReference.where(kind: "author", local_id: id).where("original_id < 0").exists?
    end

    def issue(kind, id, reason)
      @package.add("issue", kind: kind, id: id, reason: reason)
    end
  end
end
