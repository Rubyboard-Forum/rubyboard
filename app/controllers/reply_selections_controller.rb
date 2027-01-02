class ReplySelectionsController < ApplicationController
  before_action :require_member
  before_action :load_topic
  rescue_from ReplySelection::Invalid, TopicTransfer::Invalid, PostRemoval::Conflict,
    ActiveRecord::RecordInvalid, with: :retry_selection

  def new
    if params[:post_id].present?
      raise ActiveRecord::RecordNotFound unless params[:post_id].to_s.match?(/\A[1-9]\d{0,17}\z/)

      first = @topic.posts.numbered.find(params[:post_id])
    end
    @selection = ReplySelection.new(current_member, @topic, operation: "split", posts: [first&.id].compact)
    requested = first ? (first.reply_number.to_i - 1) / per_page + 1 : params[:page]
    load_page(requested)
  end

  def review
    @selection = selection
    if params[:page_to]
      load_page(params[:page_to] == "jump" ? params[:jump_to] : params[:page_to])
      render :new
    else
      @selection.review!
    end
  end

  def create
    @selection = selection
    if params[:edit]
      load_page(params[:page])
      return render :new
    end
    destination = @selection.apply!(params[:confirmation])
    redirect_to destination, status: :see_other, notice: t(@selection.split? ? "reply_selection.split_done" : "reply_selection.hide_done",
      count: @selection.ids.size)
  end

  private

  def per_page = board_config.posts_per_page

  def selection
    fields = params.permit(:title, :reason, :operation, posts: [])
    ReplySelection.new(current_member, @topic, fields)
  end

  def load_topic
    @topic = Topic.visible_to(current_member).find(params[:topic_id])
    @forum = @topic.forum
    forbidden unless forum_access.moderator?(@forum) && (!@topic.board_pin? || forum_access.owner?)
  end

  def load_page(requested)
    pagination = Pagination.new(@topic.posts.count, per_page: per_page, requested: requested)
    @page, @pages, @offset = pagination.page, pagination.pages, pagination.offset
    @posts = @topic.posts.preload(:member).offset(@offset).limit(per_page).to_a
    if @selection.drop_unavailable!
      flash.now[:alert] ||= t("reply_selection.changed")
    end
    @other_ids = @selection.ids - @posts.map(&:id)
  end

  def retry_selection(error)
    @topic = Topic.visible_to(current_member).find(@topic.id)
    @forum = @topic.forum
    raise ForumWrite::Forbidden unless ForumAccess.new(current_member).moderator?(@forum)

    flash.now[:alert] = error.is_a?(PostRemoval::Conflict) ? t("reply_selection.changed") : error.message
    @selection ||= ReplySelection.new(current_member, @topic, operation: "split")
    load_page(params[:page])
    render :new, status: :unprocessable_content
  end
end
