module BoardMove
  class EditImport
    def initialize(source)
      @source = source
    end

    def add(row)
      EditRecord.validate!(row)
      post = Post.find(mapped_id("post", row.fetch("post")))
      time = Time.at(row.fetch("time")).utc
      raise Invalid, "Edit predates publication" if time.to_i < post.created_at.to_i

      editor_id = mapped_editor(row["editor"]) if row.key?("editor")
      post.historical_edits.create!(edited_at: time, edit_count: row.fetch("count"),
        editor_id: editor_id, reason: row["reason"])
      if !post.last_edited_at || time > post.last_edited_at
        post.update_column(:last_edited_at, time)
      end
    end

    private

    def mapped_id(kind, id)
      reference = ImportReference.find_by(source: @source, kind: kind, original_id: id)
      raise Invalid, "Edit references an excluded #{kind}" unless reference
      reference.local_id
    end

    def mapped_editor(id)
      local_id = mapped_id("author", id)
      identity = ArchiveIdentity.find_by(member_id: local_id)
      raise Invalid, "Edit references an unverified editor" unless identity && identity.status != "guest"
      local_id
    end
  end
end
