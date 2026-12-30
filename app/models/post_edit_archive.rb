# Shared allowlist for the member's private ZIP and the portable owner export.
# Callers provide their permitted live posts; previous bodies are never read.
class PostEditArchive
  REVISION_FIELDS = %i[id post_id editor_id created_at].freeze
  HISTORICAL_FIELDS = %i[id post_id editor_id edited_at edit_count reason].freeze

  def initialize(posts)
    @posts = posts.reselect(:id)
    @editor_names = {}
  end

  def revisions
    PostRevision.where(post_id: @posts).select(*REVISION_FIELDS).preload(:editor)
  end

  def historical_edits
    HistoricalPostEdit.where(post_id: @posts).select(*HISTORICAL_FIELDS).preload(:editor)
  end

  def editor_name(editor)
    return unless editor

    @editor_names.fetch(editor.id) do
      # Use the same attribution label as the author's edit history for
      # disabled imported accounts, without exposing their generated handle.
      reference = ImportReference.find_by(kind: "author", local_id: editor.id) if editor.suspended_at? && !editor.password_digest?
      @editor_names[editor.id] = reference&.original_name || editor.name
    end
  end
end
