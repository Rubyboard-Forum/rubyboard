class RemovalsController < ApplicationController
  include Moderation::SpamCleanupNavigation

  before_action :require_member
  before_action :load_post

  def new
    render :confirm
  end

  def create
    change
  end

  def edit
    render :confirm
  end

  def update
    change
  end

  private

  def load_post
    @restore = action_name.in?(%w[edit update])
    posts = @restore ? Post.removed : Post.all
    @post = posts.joins(:topic).where(topics: { forum_id: forum_access.ids_for(:moderate) }).find(params[:post_id])
    @forum = @post.topic.forum
    raise ActiveRecord::RecordNotFound if @restore && @post.removal_event.forum_id != @forum.id
    forbidden if @post.topic.board_pin? && !forum_access.owner?
    @context_params = {}
    if params.key?(:receipt_id)
      load_receipt
    elsif params.key?(:report_id)
      @return_report = matching_report(params[:report_id])
      raise ActiveRecord::RecordNotFound unless @return_report
      @case_filters = Moderation::ReportsController.queue_filters(queue: params[:queue], sort: params[:sort], page: params[:page], forum_id: params[:forum_id])
      load_log_return
      @case_filters.merge!(@log_return.context_params) if @log_return
      @context_params = @case_filters.merge(report_id: @return_report.id)
      @return_path = moderation_report_path(@return_report, **@case_filters)
    elsif params[:log_return] == "1"
      raise ActiveRecord::RecordNotFound unless @restore
      load_log_return
      @context_params = @log_return.context_params
      @return_path = @log_return_path
    end
  end

  # Only an exact removal event can lead back to a visible receipt.
  # A later deletion of the same post belongs to a different decision.
  def load_receipt
    id = params[:receipt_id].to_s
    unless @restore && !params.key?(:report_id) && /\A[1-9][0-9]{0,18}\z/.match?(id) && id.to_i < 2**63
      raise ActiveRecord::RecordNotFound
    end
    receipt = SpamCleanupBatch.visible_to(current_member).joins(:items)
      .where(spam_cleanup_items: { moderation_event_id: @post.removal_event_id }).find(id.to_i)
    load_receipt_filters
    @context_params = @receipt_filters.merge(receipt_id: receipt.id)
    @return_path = spam_cleanup_batch_path(receipt, **@receipt_filters)
  end

  # A case return is permitted only for a report this moderator can still
  # review, about this exact post in its original forum.
  def matching_report(id)
    return unless /\A[1-9][0-9]{0,18}\z/.match?(id.to_s) && id.to_i.between?(1, 2**63 - 1)
    return unless Post.with_removed.joins(:topic).where(id: @post.id, topics: { forum_id: @forum.id }).exists?
    filter = Moderation::QueueForumFilter.new(params[:forum_id], forum_ids: forum_access.ids_for(:moderate))
    filter.apply(Report.reviewable_by(current_member)).find_by(id: id.to_i, post_id: @post.id, forum_id: @forum.id)
  end

  def change
    @reason = params[:reason] if params[:reason].is_a?(String)
    updated = PostRemoval.change!(@post, actor: current_member, reason: @reason,
      revision: params[:revision], restore: @restore)
    report = matching_report(@return_report.id) if @return_report
    destination = if report
      moderation_report_path(report, **@case_filters)
    elsif @receipt_filters || (@log_return && !@return_report)
      @return_path
    elsif @restore
      helpers.post_link(updated)
    else
      moderation_log_path
    end
    notice = t(@restore ? "post_removal.restored" : "post_removal.deleted")
    redirect_to destination, notice: notice, status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    render :confirm, status: :unprocessable_content
  rescue PostRemoval::Conflict
    flash.now[:alert] = t("post_removal.changed")
    render :confirm, status: :conflict
  end
end
