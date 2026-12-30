# Historical staff records have no transitions, notifications or permissions.
# Source IDs stay inside the sealed payload and local links can disappear
# independently if a referenced post or account is purged.
class ImportedHistory < ApplicationRecord
  ACCESS_SNAPSHOT_KIND = "access_snapshot".freeze

  encrypts :payload

  HIDDEN_KINDS = [BoardMove::MemberVisibility::KIND, *BoardMove::MessageCases::KINDS, BoardMove::HiddenFile::PART, ACCESS_SNAPSHOT_KIND, BoardMove::WatchHistory::KIND,
    *BoardMove::MemberNotes::KINDS, BoardMove::ReportReopening::TOMBSTONE, *BoardMove::AlertHistory::KINDS, *BoardMove::StaffHistory::KINDS,
    *BoardMove::SmfHistoryDetails::KINDS, *BoardMove::SmfCases::KINDS, *BoardMove::HiddenSmfPoll::KINDS].freeze

  scope :available, ->(at = Time.current) { where("expires_at IS NULL OR expires_at > ?", at) }
  scope :reviewable, -> {
    available.where.not(kind: HIDDEN_KINDS)
      .where.not(original_table: ACCESS_SNAPSHOT_KIND)
  }
  scope :pending_submissions, -> { where(kind: "pending").or(where(pending_file: true)) }
  scope :recent, -> { order(occurred_at: :desc, id: :desc) }

  def self.reviewable_kind?(kind)
    BoardMove::HistoryRecord::KINDS.include?(kind) && !HIDDEN_KINDS.include?(kind)
  end

  # A snapshot can span many encrypted history chunks. Only its first
  # chunk counts, and the web interface never loads its payload.
  def self.access_snapshot_counts(source)
    available.where(source: source, kind: ACCESS_SNAPSHOT_KIND, original_table: ACCESS_SNAPSHOT_KIND, original_id: 1)
      .group(:engine).distinct.count(:origin)
  end

  def self.staff_history_counts(source)
    available.where(source: source, kind: BoardMove::StaffHistory::KINDS).group(:kind).count
  end

  # Only the header bears the original byte count. Expired bytes still occupy
  # storage until the scheduled purge deletes the header and every part.
  def self.file_bytes = where.not(byte_size: nil).sum(:byte_size)

  def self.versions_for(post, reader)
    return none unless reader && post.member_id == reader.id
    author_versions(reader).where(post_id: post.id).recent
  end

  def self.author_versions(reader)
    return none unless reader&.login_allowed?
    available.where(engine: "rubyboard", kind: "revision", original_table: "post_revisions", member_id: reader.id,
      post_id: Post.visible_to(reader).where(member_id: reader.id).select(:id))
  end

  def self.purge_expired!
    # One cutoff and one statement keep a file and its parent together.
    where("expires_at <= ?", Time.current).delete_all
  end

  def readonly? = persisted?

  def fields = JSON.parse(payload).fetch("data")

  def transfer
    row = JSON.parse(payload)
    mapped = BoardMove::HistoryRecord.remap(row) { |key, _| self["#{key}_id"] }
    if mapped["kind"] == BoardMove::SmfHistoryDetails::BOARD_READ && mapped["post"] &&
        !Post.joins(:topic).where(id: mapped["post"], topics: { forum_id: mapped["forum"] }).exists?
      mapped.delete("post")
    end
    if mapped["kind"] == BoardMove::NativeTopicRatings::KIND && mapped["member"] &&
        !Member.exists?(id: mapped["member"], closed_at: nil)
      mapped.delete("member")
    end
    mapped
  end
end
