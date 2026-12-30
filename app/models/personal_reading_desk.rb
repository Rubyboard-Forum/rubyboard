# Private board-index lists. Every list starts from the reader's current access.
class PersonalReadingDesk
  Row = Data.define(:label, :context, :target, :kind)
  CANDIDATE_MULTIPLIER = 3
  POST_SCAN_LIMIT = 100

  def initialize(reader, lines)
    @reader = reader
    @lines = lines.to_i.clamp(1, 12)
  end

  def rows(component)
    return [] unless @reader&.login_allowed? && access.signed_in?

    case component
    when "watch_desk" then followed
    when "draft_shelf" then drafts
    when "search_book" then searches
    when "last_visit" then places
    else []
    end
  end

  private

  def access = @access ||= ForumAccess.for(@reader)
  def muted = ForumMute.where(member: @reader).select(:forum_id)
  def topics = Topic.visible_to(@reader).where.not(forum_id: muted)

  def followed
    subscribed = TopicFollow.where(member: @reader, kind: "subscription").select(:topic_id)
    candidates = topics.where(id: subscribed).with_read_position(@reader)
    unread = Post.where("posts.topic_id = topics.id AND posts.id > COALESCE(read_marks.post_id, 0)")
    reading_rows(candidates.where(unread.arel.exists), unread.order(:id), forward: true)
  end

  def drafts
    base = Draft.visible_to(@reader).working
    forums = base.where(destination_type: "Forum").where.not(destination_id: muted)
    replies = base.where(destination_type: "Topic")
      .where.not(destination_id: Topic.where(forum_id: muted).select(:id))
    forums.or(replies).select(:id, :destination_type, :destination_id, :updated_at)
      .order(updated_at: :desc, id: :desc).limit(@lines * CANDIDATE_MULTIPLIER).preload(:destination).filter_map do |draft|
        target = draft.destination
        if target.is_a?(Forum)
          next unless access.allowed?(target, :create_topic)

          Row.new(target.name, I18n.t("personal_plugins.new_topic"), target, :new_topic)
        elsif target.is_a?(Topic)
          next if target.locked? || !access.allowed?(target.forum_id, :reply)

          Row.new(target.title, I18n.t("personal_plugins.reply"), target, :reply)
        end
      end.first(@lines)
  end

  def searches
    entries = SavedSearch.available_to(@reader).where(forum_id: nil)
    scoped = SavedSearch.available_to(@reader).where.not(forum_id: nil).where.not(forum_id: muted)
    entries.or(scoped).select(:id, :name, :forum_id).order(id: :desc).limit(@lines).then do |saved|
      forums = Forum.visible_to(@reader).where(id: saved.filter_map(&:forum_id)).index_by(&:id)
      saved.filter_map do |search|
        next if search.forum_id && !forums.key?(search.forum_id)

        context = search.forum_id ? forums.fetch(search.forum_id).name : I18n.t("personal_plugins.all_forums")
        Row.new(search.name, context, search, :search)
      end
    end
  end

  # Read marks can also come from a board or forum catch-up. They have no
  # visit timestamps, so order by discussion activity and label them as places.
  def places
    candidates = topics.with_read_position(@reader).where.not(read_marks: { post_id: nil })
    read = Post.where("posts.topic_id = topics.id AND posts.id <= read_marks.post_id")
    reading_rows(candidates, read.order(id: :desc), forward: false)
  end

  # Seek to one visible post per topic. Avoid loading entire replies
  # or running a separate read-mark and ignore query for every row.
  def reading_rows(scope, posts, forward:)
    nearest = posts.select(:id).limit(1).arel.as("reading_post_id")
    candidates = scope.select("topics.*", nearest).recent.preload(:forum)
      .limit(@lines * CANDIDATE_MULTIPLIER).to_a
    targets = Post.where(id: candidates.map(&:reading_post_id)).select(:id, :topic_id, :member_id).index_by(&:id)
    ignored = ignored_authors(targets.values)
    candidates.lazy.filter_map do |topic|
      next unless post = targets[topic.reading_post_id]
      if collapsed?(topic, post, ignored)
        post = alternative_post(topic, post, forward:)
      end
      Row.new(topic.title, topic.forum.name, post, :post) if post
    end.first(@lines)
  end

  # Only an ignored author at the exact reading position requires a scan.
  def alternative_post(topic, post, forward:)
    scope = Post.where(topic_id: topic.id)
    scope = forward ? scope.where("id > ?", post.id).order(:id) : scope.where("id < ?", post.id).order(id: :desc)
    posts = scope.limit(POST_SCAN_LIMIT - 1).select(:id, :topic_id, :member_id).to_a
    ignored = ignored_authors(posts)
    posts.find { |candidate| !collapsed?(topic, candidate, ignored) }
  end

  def ignored_authors(posts)
    ignored = MemberIgnore.where(member: @reader).select(:ignored_id)
    Member.where(id: ignored).where(id: posts.map(&:member_id)).select(:id, :role).index_by(&:id)
  end

  def collapsed?(topic, post, ignored)
    author = ignored[post.member_id]
    author && MemberIgnore.collapsible?(@reader, topic, author)
  end
end
