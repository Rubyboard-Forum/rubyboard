class PostSearch
  PER_PAGE = 20

  attr_reader :topic, :query, :author, :forum_id, :from, :to, :page, :pages, :count, :posts, :error

  def initialize(member, params)
    @query = params[:q].to_s.strip.first(100)
    @author = params[:author].to_s.strip.first(25)
    @forum_id = params[:forum_id].to_s.first(20)
    @from = params[:from].to_s.first(11)
    @to = params[:to].to_s.first(11)

    if params[:topic_id].present?
      id = params[:topic_id].to_s
      raise ActiveRecord::RecordNotFound unless id.match?(/\A[1-9]\d{0,17}\z/)
      @topic = Topic.visible_to(member).find(id)
    end
    @group_topics = !@topic && params[:view] == "topics"
    matches = matching_posts(member)
    if grouped?
      # Select the newest matching reply, never an unrelated last post.
      grouped = matches.group(:topic_id).select("MAX(posts.id)")
      matches = Post.where(id: grouped)
    end
    @count = matches.count
    pagination = Pagination.new(count, per_page: PER_PAGE, requested: params[:page])
    @page = pagination.page
    @pages = pagination.pages
    @posts = matches.order(created_at: :desc, id: :desc).preload(:member, topic: :forum)
      .offset(pagination.offset).limit(PER_PAGE)
  end

  def grouped? = @group_topics

  def display_options
    { topic_id: topic&.id, view: ("topics" if grouped?) }.compact
  end

  def saved_filters
    grouped? ? filters.merge(view: "topics") : filters
  end

  def filters
    { q: query, author: author, forum_id: forum_id, from: from, to: to }.compact_blank
  end

  private

  def matching_posts(member)
    return Post.none if filters.empty?
    start_date, end_date = date(from), date(to)
    if start_date && end_date && start_date > end_date
      @error = I18n.t("reading_discovery.date_order")
      return Post.none
    end

    scope = Post.visible_to(member)
    scope = scope.where(topic_id: topic.id) if topic
    if forum_id.present?
      unless forum_id.match?(/\A[1-9]\d{0,18}\z/)
        @error = I18n.t("reading_discovery.forum_format")
        return Post.none
      end
      scope = scope.where(topic_id: Topic.where(forum_id: forum_id).select(:id))
    end
    if author.present?
      names = Member.attributed.where("LOWER(members.name) = ?", author.downcase)
      scope = scope.where(member_id: names.select(:id))
    end
    scope = scope.where("posts.created_at >= ?", start_date.in_time_zone) if start_date
    scope = scope.where("posts.created_at < ?", end_date.tomorrow.in_time_zone) if end_date
    return scope if query.empty?

    # Each word is a quoted prefix. The search box never accepts FTS operators.
    words = query.scan(/[[:alnum:]]+/).uniq
    return Post.none if words.empty?
    Index.filter(scope, words, in_topic: topic.present?)
  rescue Date::Error
    @error = I18n.t("reading_discovery.date_format")
    Post.none
  end

  def date(value)
    return if value.blank?
    raise Date::Error unless value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
    Date.iso8601(value)
  end

  class Index
    def self.filter(scope, words, in_topic: false)
      Post.with_connection do |db|
        index = backend(db)
        index.ensure_ready!(db)
        return index.filter(scope, words, body: :all) if in_topic

        # Titles are repeated in the full-text index. A title alone should
        # lead to the opener once, not turn every reply into a search hit.
        matches = index.filter(scope, words)
        body_hits = index.filter(matches, words, body: :any)
        openers = matches.where(<<~SQL.squish)
          posts.id = (SELECT MIN(start.id) FROM posts AS start
            WHERE start.topic_id = posts.topic_id AND start.removed_at IS NULL)
        SQL
        body_hits.or(openers)
      end
    end

    def self.ensure_ready!
      Post.with_connection { |db| backend(db).ensure_ready!(db) }
    end

    def self.rebuild!
      Post.with_connection { |db| backend(db).rebuild!(db) }
    end

    def self.backend(db)
      db.adapter_name == "PostgreSQL" ? PostgresIndex : SqliteIndex
    end
    private_class_method :backend
  end
end
