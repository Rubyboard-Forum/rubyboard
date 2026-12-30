module RankLabelsHelper
  def rank_label(member, visible_posts)
    return if member.closed?
    @rank_ladder ||= Rank::Ladder.new
    rank = @rank_ladder.for(member, visible_posts: visible_posts)
    tag.span(rank.name, class: "rank-label", title: "Rank") if rank
  end
end
