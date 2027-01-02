# A visit to page seven does not say anything about pages two to six.
# The browser reports individual posts. Only an unbroken run advances the cursor.
class ReadingPlace
  attr_reader :revision, :next_post, :number

  def initialize(member, topic)
    @member, @topic = member, topic
  end

  def load
    mark = @member.read_marks.find_by(topic: @topic)
    @revision = mark&.revision.to_i
    position = mark&.post_id.to_i
    @next_post = @topic.posts.where("id > ?", position).first
    @number = position.zero? ? 1 : @topic.posts.where("id <= ?", position).count + 1 if @next_post
    self
  end

  def seen!(ids, revision)
    change do |mark|
      next if mark.revision.to_s != revision.to_s

      seen = @topic.posts.where(id: ids).pluck(:id).to_set
      next if seen.empty?

      pending = @topic.posts.where("id > ?", mark.post_id).limit(seen.size).pluck(:id)
      through = pending.take_while { |id| seen.include?(id) }.last
      mark.update!(post_id: through) if through
      read_alerts(seen.to_a)
    end
  end

  def mark!(post_id, unread:)
    raise ActiveRecord::RecordNotFound unless post_id.to_s.match?(/\A[1-9]\d{0,17}\z/)

    change do |mark|
      post = @topic.posts.find(post_id)
      if unread
        previous = @topic.posts.where("id < ?", post.id).maximum(:id) || 0
        mark.update!(post_id: previous, revision: mark.revision + 1)
      else
        mark.update!(post_id: post.id) if post.id > mark.post_id
        read_alerts(@topic.posts.where(id: ..post.id).reorder(nil).select(:id))
      end
      post
    end
  end

  private

  def change
    @topic.with_lock do
      @member.lock!
      ForumWrite.check!(@member, @topic.forum_id, :read)
      mark = @member.read_marks.find_or_initialize_by(topic: @topic)
      mark.post_id ||= 0
      yield mark
    end
  end

  def read_alerts(posts)
    Alert.where(member: @member, post_id: posts).unread.update_all(read_at: Time.current)
  end
end
