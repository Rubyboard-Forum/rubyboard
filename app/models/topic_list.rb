# Load only the two authors and post IDs needed for each topic row.
class TopicList
  Row = Data.define(:topic, :first, :last, :replies, :unread)
  Statistics = Data.define(:topic_id, :first_post_id, :last_post_id, :post_count)
  private_constant :Statistics

  attr_reader :page, :pages, :rows

  def initialize(scope, member, requested_page, per_page:)
    pagination = Pagination.new(scope.count, per_page: per_page, requested: requested_page)
    @page = pagination.page
    @pages = pagination.pages
    topics = scope.preload(:forum).offset(pagination.offset).limit(per_page).to_a
    topic_ids = topics.map(&:id)
    stats = Post.visible_to(member).where(topic_id: topic_ids).group(:topic_id)
      .pluck(:topic_id, Arel.sql("MIN(id)"), Arel.sql("MAX(id)"), Arel.sql("COUNT(*)"))
      .map { |values| Statistics.new(*values) }
    post_ids = stats.flat_map { |stat| [stat.first_post_id, stat.last_post_id] }
    first_and_last_posts = Post.visible_to(member).where(id: post_ids).includes(:member).index_by(&:id)
    stats_by_topic = stats.index_by(&:topic_id)
    unread = member ? Topic.unread_by(member).where(id: topic_ids).pluck(:id).to_set : Set.new
    @rows = topics.map do |topic|
      stat = stats_by_topic[topic.id]
      first_post = first_and_last_posts[stat&.first_post_id]
      last_post = first_and_last_posts[stat&.last_post_id]
      replies = [stat&.post_count.to_i - 1, 0].max
      Row.new(topic, first_post, last_post, replies, unread.include?(topic.id))
    end
  end
end
