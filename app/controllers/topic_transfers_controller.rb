class TopicTransfersController < ApplicationController
  before_action :require_member
  before_action :load_source

  def new
    @forums = Forum.where(id: forum_access.ids_for(:moderate)).where.not(id: @forum.id).order(:name)
    @first = @topic.posts.find(params[:post_id]) if params[:post_id].present?
    load_merge_targets unless @first
    @revision = TopicTransfer.revision(@topic)
  end

  def create
    fields = params.permit(:operation, :reason, :forum_id, :post_id, :title, :destination_id, :confirm, :revision)
    target = TopicTransfer.new(current_member, @topic, fields).apply!
    redirect_to target, notice: t("moderation_forms.discussion_updated"), status: :see_other
  rescue TopicTransfer::Invalid, ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.message
    @topic.reload
    new
    render :new, status: :unprocessable_content
  end

  private

  def load_merge_targets
    @query = params[:destination].to_s.strip.first(120)
    topics = Topic.visible_to(current_member).where(forum: @forum).where.not(id: @topic.id)
    topics = topics.where(board_pin: false) unless current_member.staff?
    if @query.match?(/\A#\d{1,18}\z/)
      topics = topics.where(id: @query.delete_prefix("#"))
    elsif @query.present?
      topics = topics.where("LOWER(title) LIKE LOWER(?) ESCAPE '!'", "%#{Topic.sanitize_sql_like(@query, '!')}%")
    end
    set_pagination(topics.count, per_page: 20)
    @destinations = topics.recent.offset(@offset).limit(20)
  end

  def load_source
    @topic = Topic.visible_to(current_member).find(params[:topic_id])
    @forum = @topic.forum
    forbidden unless forum_access.moderator?(@forum) && (!@topic.board_pin? || current_member.staff?)
  end
end
