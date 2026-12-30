class ImportedRank < ApplicationRecord
  class Conflict < StandardError; end

  belongs_to :rank, optional: true
  has_many :holders, class_name: "ImportedRankHolder", dependent: :delete_all

  def revision
    hash = Digest::SHA256.new
    hash.update([id, source, original_id, label, minimum_posts, stars, image, rank_id].to_json)
    holders.joins(:member).in_batches(of: 500) do |page|
      page.order(:id).pluck(:member_id, "members.name", "members.rank_id", "members.closed_at").each do |row|
        hash.update(row.to_json)
      end
    end
    hash.hexdigest
  end

  # Distinct sources can agree on the wording and still mean different
  # things. Only a new, conflict-free rank can become part of this board.
  def adopt!(revision:)
    with_lock do
      raise Conflict if rank_id || revision != self.revision
      raise Conflict if minimum_posts && holders.exists?
      adopted = Rank.create!(name: label, minimum_posts: minimum_posts)
      holders.in_batches(of: 500) do |page|
        ids = page.pluck(:member_id)
        archived = ArchiveIdentity.where(member_id: ids).where.not(status: "guest").select(:member_id)
        changed = Member.where(id: archived, rank_id: nil, closed_at: nil, role: "member").update_all(rank_id: adopted.id)
        raise Conflict unless changed == ids.size
      end
      update!(rank: adopted)
      holders.delete_all
      adopted
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    raise Conflict
  end
end
