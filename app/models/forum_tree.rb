# The board index and subforum panels use the same roll-up. Query count stays
# independent of the number of rows and the depth of the tree.
class ForumTree
  Summary = Data.define(:topics, :posts, :latest, :unread)
  attr_reader :post_count, :topic_count

  def initialize(member)
    @branches = Forum.listed_for(member).in_board_order.group_by(&:parent_id)
    @readable = Forum.visible_to(member).pluck(:id).to_set
    @topics = Topic.visible_to(member).group(:forum_id).count
    @posts = Post.visible_to(member).joins(:topic).group("topics.forum_id").count
    @topic_count = @topics.values.sum
    @post_count = @posts.values.sum
    latest = Post.visible_to(member).joins(:topic).group("topics.forum_id").maximum("posts.id")
    @latest = Post.visible_to(member).includes(:member, :topic).where(id: latest.values).index_by { |post| post.topic.forum_id }
    @unread = member ? Topic.unread_by(member).pluck(:forum_id).to_set : Set.new
    if member && @unread.any?
      # SMF board visits affect only the board index badge. A current
      # published anchor must still belong to that board, and newer posts
      # remain unread. Individual topic progress is untouched.
      seen = ImportedHistory.available.where(member_id: member.id, kind: BoardMove::SmfHistoryDetails::BOARD_READ,
        forum_id: @unread.to_a).joins("JOIN posts ON posts.id=imported_histories.post_id AND posts.removed_at IS NULL")
        .joins("JOIN topics ON topics.id=posts.topic_id AND topics.forum_id=imported_histories.forum_id")
        .group("imported_histories.forum_id").minimum("imported_histories.post_id")
      @unread.delete_if { |forum| seen[forum] && latest[forum] && seen[forum] >= latest[forum] }
    end
    @summaries = {}
  end

  def category_ids
    @branches.fetch(nil, []).map(&:category_id).uniq
  end

  def readable?(forum)
    @readable.include?(forum.id)
  end

  def roots(category)
    @branches.fetch(nil, []).select { |forum| forum.category_id == category.id }
  end

  def children(forum)
    @branches.fetch(forum.id, [])
  end

  def summary(forum)
    @summaries[forum.id] ||= begin
      below = children(forum).map { |child| summary(child) }
      Summary.new(
        @topics.fetch(forum.id, 0) + below.sum(&:topics),
        @posts.fetch(forum.id, 0) + below.sum(&:posts),
        (below.filter_map(&:latest) << @latest[forum.id]).compact.max_by(&:id),
        @unread.include?(forum.id) || below.any?(&:unread)
      )
    end
  end
end
