# Read-only selectors for the optional community panels. Their result rows
# contain display fields only, including for photos and post permalinks.
class CommunityPlugins
  Ballot = Data.define(:topic_id, :title, :forum_id, :forum_name, :question, :deadline, :status)
  Pick = Data.define(:post_id, :title, :topic_title, :forum_id, :forum_name, :thanks)
  Photo = Data.define(:id, :post_id, :alt_text, :topic_title)

  OPENING_POST = <<~SQL.squish.freeze
    INNER JOIN posts AS opening_posts ON opening_posts.id = (
      SELECT opener.id FROM posts AS opener WHERE opener.topic_id = topics.id ORDER BY opener.id LIMIT 1
    )
  SQL

  def initialize(plugin, reader, forum: nil, topic: nil)
    @hook = plugin.options.fetch("hook")
    @reader = reader
    @forum_id = topic&.forum_id || forum&.id
    @topic_id = topic&.id
    @limit = plugin.options.fetch("lines")
  end

  def ballots(read_only:, now: Time.current)
    within_deadline = Poll::DURATIONS.reduce(Poll.where(days: nil)) do |scope, days|
      scope.or(Poll.where(days: days).where("polls.created_at > ?", now - (24 * days).hours))
    end
    rows = Poll.joins(topic: :forum).merge(within_deadline)
      .where(topic_id: started_topics.where(locked: false).select(:id), closed_at: nil)
      .where(historical_counts: nil).order(created_at: :desc, id: :desc).limit(@limit)
    rows = exclude_ignored(rows, :member_id).pluck("polls.id", "topics.id", "topics.title", "forums.id", "forums.name",
      "polls.question", "polls.created_at", "polls.days")
    voted = if @reader && rows.any?
      PollVote.where(member: @reader, poll_id: rows.map(&:first)).pluck(:poll_id).to_set
    else
      Set.new
    end
    access = ForumAccess.for(@reader) if @reader
    rows.map do |id, topic_id, title, forum_id, forum_name, question, opened_at, days|
      status = if voted.include?(id)
        :voted
      elsif !read_only && access&.allowed?(forum_id, :reply)
        :vote
      else
        :view
      end
      deadline = opened_at + (24 * days).hours if days
      Ballot.new(topic_id, title, forum_id, forum_name, question, deadline, status)
    end
  end

  def picks
    total = Arel.sql("COUNT(post_thanks.id)")
    posts.joins(:post_thanks, topic: :forum).group("posts.id", "topics.id", "forums.id").order(total.desc, id: :desc).limit(@limit)
      .pluck("posts.id", "posts.subject", "topics.title", "forums.id", "forums.name", total)
      .map do |id, subject, topic_title, forum_id, forum_name, thanks|
        Pick.new(id, subject.presence || topic_title, topic_title, forum_id, forum_name, thanks)
      end
  end

  def photos
    photos_scope.order(created_at: :desc, id: :desc).limit(@limit).joins(post: :topic)
      .pluck("post_images.id", "post_images.post_id", "post_images.alt_text", "topics.title")
      .map { |values| Photo.new(*values) }
  end

  def photos_scope
    PostImage.where(post_id: posts(own_topic: true).select(:id))
  end

  def anniversaries(today: Date.current)
    scope = started_topics
    first_year = scope.minimum(:created_at)&.in_time_zone&.year
    return [] unless first_year && first_year < today.year

    windows = (first_year...today.year).filter_map do |year|
      next unless Date.valid_date?(year, today.month, today.day, Date::GREGORIAN)

      day = Date.new(year, today.month, today.day, Date::GREGORIAN)
      after = day.next_day
      start = Time.zone.local(day.year, day.month, day.day).utc
      finish = Time.zone.local(after.year, after.month, after.day).utc
      [start, finish] if start < finish
    end
    return [] if windows.empty?

    # The UTC days are a cheap prefilter. The per-year ranges account for
    # historical offset changes, DST and dates that a zone skipped entirely.
    utc_days = windows.flat_map do |start, finish|
      (start.to_date..(finish - 1.second).to_date).map { |day| day.strftime("%m-%d") }
    end.uniq
    postgresql = Topic.with_connection { |db| db.adapter_name == "PostgreSQL" }
    bounds = postgresql ? "(CAST(? AS timestamp), CAST(? AS timestamp))" : "(?, ?)"
    calendar_day = postgresql ? "to_char(topics.created_at, 'MM-DD')" : "substr(topics.created_at, 6, 5)"
    values = windows.map { |window| Topic.sanitize_sql_array([bounds, *window]) }.join(", ")
    scope.with(anniversary_windows: Arel.sql("VALUES #{values}"))
      .where("#{calendar_day} IN (?)", utc_days)
      .where(<<~SQL.squish)
        EXISTS (SELECT 1 FROM anniversary_windows WHERE topics.created_at >= anniversary_windows.column1
          AND topics.created_at < anniversary_windows.column2)
      SQL
      .order(created_at: :desc, id: :desc).limit(@limit).includes(:forum)
  end

  private

  def topics(own_topic: false)
    scope = Topic.visible_to(@reader)
    scope = scope.where(forum_id: @forum_id) if @forum_id
    if @topic_id
      own_topic ? scope.where(id: @topic_id) : scope.where.not(id: @topic_id)
    elsif @reader && !@forum_id && BoardPlugin::HOME.include?(@hook)
      ForumMute.excluding_muted(scope, @reader)
    else
      scope
    end
  end

  def started_topics
    scope = topics.joins(OPENING_POST).where(opening_posts: { removed_at: nil })
    @reader ? scope.where.not(opening_posts: { member_id: ignored_members }) : scope
  end

  def posts(own_topic: false)
    exclude_ignored(Post.where(topic_id: topics(own_topic: own_topic).select(:id)), :member_id)
  end

  # Optional discovery panels omit ignored authors altogether. The normal
  # topic page still follows its own moderation and pinned-post rules.
  def exclude_ignored(scope, author_column)
    @reader ? scope.where.not(author_column => ignored_members) : scope
  end

  def ignored_members
    MemberIgnore.where(member: @reader).select(:ignored_id)
  end
end
