class TopicsController < ApplicationController
  include Composing
  after_action :record_topic_view, only: :show
  before_action :require_member, only: [:new, :create, :unread, :edit, :update]
  before_action :load_moderated_topic, only: [:edit, :update]

  def index
    @feed = TopicFeed.new(current_member, params[:view])
    @list = TopicList.new(@feed.topics, current_member, params[:page], per_page: board_config.topics_per_page)
  end

  # Polling is read-only. Only a visit to the reply advances read marks.
  def activity
    after = params[:after].to_s
    return head :bad_request unless after.match?(/\A[0-9]{1,18}\z/)

    topic = Topic.visible_to(current_member).find(params[:id])
    reply = topic.posts.where("posts.id > ?", after.to_i).pick(:id)
    render json: { path: reply && post_path(reply) }
  end

  def unread
    topic = Topic.visible_to(current_member).find(params[:id])
    post = topic.first_unread(current_member) || topic.posts.last
    redirect_to post ? helpers.post_link(post) : topic_path(topic), status: :found
  end

  def edit
  end

  def update
    scope = params[:pin_scope].to_s
    return head :unprocessable_content unless %w[none forum board].include?(scope)

    @topic.with_lock do
      access = ForumWrite.check!(current_member, @topic.forum_id, :moderate)
      if @topic.board_pin? || scope == "board"
        raise ForumWrite::Forbidden unless access.owner?
      end
      reason = params[:reason].to_s.strip
      unless (1..400).cover?(reason.length)
        @topic.errors.add(:base, t("member_forms.reason_required"))
        raise ActiveRecord::RecordInvalid, @topic
      end
      @topic.assign_attributes(title: params[:title].to_s.strip,
        pinned: scope != "none", board_pin: scope == "board")
      @topic.locked = params[:locked] == "1" if params.key?(:locked)
      changes = @topic.changes.slice("title", "pinned", "board_pin", "locked")
      @topic.save!(touch: false)
      if changes.any?
        summary = changes.map { |key, (_, value)| key == "title" ? "renamed" : "#{key}=#{value}" }.join(", ")
        ModerationEvent.record!(actor: current_member, action: :change_topic, target: @topic, forum: @topic.forum,
          reason: "#{summary} · #{reason}")
      end
    end
    redirect_to @topic, notice: t("member_forms.settings_saved"), status: :see_other
  rescue ActiveRecord::RecordInvalid
    render :edit, status: :unprocessable_content
  end

  def show
    preview_skin
    @topic = Topic.visible_to(current_member).find_by(id: params[:id])
    unless @topic
      destination = Topic.visible_to(current_member).find(TopicRedirect.find(params[:id]).topic_id)
      return redirect_to destination, status: :found
    end
    @forum = @topic.forum
    load_posts
    load_prefix if TopicPrefix.table_exists?
    public_page(topic_path(@topic), page: @page) if @posts.any?
    prepare_reply if current_member
    @place = ReadingPlace.new(current_member, @topic).load if current_member && reader_visit?
  end

  def new
    @forum = Forum.visible_to(current_member).find(params[:forum_id])
    return forbidden unless forum_access.allowed?(@forum, :create_topic)
    @composition = Composition.new(current_member, @forum)
  end

  def create
    @forum = Forum.visible_to(current_member).find(params[:forum_id])
    compose(@forum)
  end

  private

  def load_prefix
    @topic_prefix = TopicLabel.for_topics([@topic])[@topic.id]
    return unless current_member && !board_config.read_only?
    return unless @topic_prefix || TopicPrefix.available(@forum, forum_access).exists?
    @can_set_prefix = TopicLabel.editable?(@topic, current_member, forum_access, @topic_prefix)
  end

  def record_topic_view
    return unless @topic && request.get? && response.status == 200 && response.media_type == "text/html"
    return if board_config.read_only? || @posts.empty?
    return unless reader_visit?

    @topic.record_view
  end

  def load_posts
    @post_count = @topic.posts.count
    per_page = board_config.posts_per_page
    set_pagination(@post_count, per_page: per_page)
    @posts = @topic.posts.includes(member: :groups).offset(@offset).limit(per_page).to_a

    author_ids = @posts.map(&:member_id).uniq
    @saved_post_ids = current_member ? SavedPost.where(member: current_member, post: @posts).pluck(:post_id).to_set : Set.new
    @post_images = PostImage.for_page(@posts)
    @post_attachments = PostAttachment.for_page(@posts)
    @citations = PostCitation.for_page(@posts, current_member)
    @reply_links = Post.reply_links_for(@posts, numbered: true)
    @staff_edits = Post.staff_edited_ids(@posts)
    @counts = Post.visible_to(current_member).counted.where(member_id: author_ids).group(:member_id).count
    if board_config.post_thanks_enabled?
      @thanks_counts, @my_thanks = PostThank.for_page(@posts, current_member)
      @can_undo_thank = current_member && !board_config.read_only?
      @can_thank = @can_undo_thank && forum_access.allowed?(@forum, :reply) && !first_post_review_required?
    end
    @message_recipients = message_recipients(author_ids)
    @collapsed_authors = MemberIgnore.collapsed_authors(current_member, @topic, @posts.map(&:member).uniq)
    return unless forum_access.moderator?(@forum)

    @warned_ids = PostWarning.warned_ids(@posts, @forum)
    @posting_bans = ForumBan.active.where(forum: @forum, member_id: author_ids).index_by(&:member_id)
  end

  def message_recipients(author_ids)
    return Set.new unless current_member && !board_config.read_only? && !first_post_review_required?

    blocked = MessageBlock.where(member: current_member, blocked_id: author_ids).pluck(:blocked_id)
    authors = @posts.map(&:member).uniq.select(&:accepts_private_messages?)
    recipients = authors.map(&:id).to_set
    recipients.delete(current_member.id)
    recipients.subtract(blocked)
  end

  def prepare_reply
    if @topic.locked?
      @locked_draft = Draft.available.exists?(member: current_member, destination: @topic)
    elsif forum_access.allowed?(@forum, :reply)
      @composition = Composition.new(current_member, @topic)
      if params.key?(:reply_to_id) && !draft_only?
        raise ActiveRecord::RecordNotFound unless @composition.select_reply(params[:reply_to_id])
      end
      if params[:quote].present? && !@composition.append_quote(@topic.posts.find(params[:quote]))
        @quote_limit_reached = true
      end
    end
  end

  def load_moderated_topic
    @topic = Topic.visible_to(current_member).find(params[:id])
    @forum = @topic.forum
    forbidden unless forum_access.moderator?(@forum) && (!@topic.board_pin? || current_member.staff?)
  end
end
