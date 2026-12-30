module BoardMove
  class RankArchive
    def initialize(source, authors)
      @source, @authors = source, authors
      @catalog = RankRecord::Catalog.new
      @ids = {}
    end

    def add(row)
      if row["type"] == "rank"
        fields = @catalog.add(row)
        entry = ImportedRank.create!(source: @source, original_id: fields["id"], label: fields["label"],
          minimum_posts: fields["minimum"], stars: fields["stars"], image: fields["image"])
        @ids[fields["id"]] = entry.id
      else
        member, rank = RankRecord.assignment!(row)
        @catalog.assign(member, rank)
        local_id = @authors.fetch(member)
        unless ArchiveIdentity.where.not(status: "guest").exists?(member_id: local_id)
          raise Invalid, "Unrecognized rank holder"
        end
        ImportedRankHolder.create!(member_id: local_id, imported_rank_id: @ids.fetch(rank))
      end
    end

    # Active ranks take precedence. Pending definitions follow the last
    # local rank ID so a second source can bring its own ladder for review.
    def self.export(package)
      catalog = RankRecord::Catalog.new
      active = ImportedRank.where.not(rank_id: nil).index_by(&:rank_id)
      Rank.find_each do |rank|
        metadata = active[rank.id]
        catalog.add("id" => rank.id, "label" => rank.name, "minimum" => rank.minimum_posts,
          "stars" => metadata&.stars || 0, "image" => metadata&.image.to_s)
      end
      next_id = catalog.definitions.keys.max.to_i
      pending = {}
      ImportedRank.where(rank_id: nil).find_each do |rank|
        next_id += 1
        pending[rank.id] = next_id
        catalog.add("id" => next_id, "label" => rank.label, "minimum" => rank.minimum_posts,
          "stars" => rank.stars, "image" => rank.image)
      end
      members = Member.where(closed_at: nil)
      members.where.not(rank_id: nil).in_batches do |batch|
        batch.pluck(:id, :rank_id).each { |member, rank| catalog.assign(member, rank) }
      end
      ImportedRankHolder.where(member_id: members.where(rank_id: nil).select(:id)).find_each do |holder|
        catalog.assign(holder.member_id, pending.fetch(holder.imported_rank_id))
      end
      catalog.write(package)
    end
  end
end
