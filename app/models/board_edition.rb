# The editor of a Small Press board chooses its lead by pinning a topic.
# A moderated opener must never hand its position to a different author.
class BoardEdition
  def initialize(reader)
    @reader = reader
  end

  def lead
    return @lead if defined?(@lead)

    stories = visible.where(pinned: true)
    posts = Post.visible_to(@reader).joins(:topic).where(topic_id: stories.select(:id))
      .where("posts.id = (SELECT MIN(op.id) FROM posts op WHERE op.topic_id = topics.id)")
    posts = posts.where.not(member_id: ignored) if @reader
    @lead = posts.order("topics.board_pin DESC, topics.id DESC").includes(:member, topic: :forum).first
  end

  def headlines
    scope = visible
    scope = scope.where.not(id: lead.topic_id) if lead
    scope = scope.where(id: Post.select(:topic_id))
    scope.recent.limit(3).includes(:forum)
  end

  private

  def visible
    @reader ? ForumMute.excluding_muted(Topic.visible_to(@reader), @reader) : Topic.visible_to(nil)
  end

  def ignored = MemberIgnore.where(member: @reader).select(:ignored_id)
end
