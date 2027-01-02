class PostReviewsController < ApplicationController
  before_action :require_member
  before_action :queue_context, only: %i[selection decide update]

  def index
    return forbidden if forum_access.ids_for(:moderate).empty? && !forum_access.owner?
    @review_filters = Moderation::PendingFilters.new(current_member, params)
    @filter = @review_filters.filter
    @forums = Forum.in_board_order.where(id: forum_access.ids_for(:moderate)).pluck(:name, :id)
    pending = PostReview.queue_for(current_member)
    counts = @review_filters.forum_scope(pending).group(:spam_signal).count
    total = counts.values.sum
    first = counts.fetch(nil, 0)
    @totals = { nil => total, "flagged" => total - first, "first" => first }
    pending = @review_filters.apply(pending)
    @total, oldest = pending.pick(Arel.star.count, PostReview.arel_table[:created_at].minimum)
    @total = @total.to_i
    @oldest_waiting = ActiveRecord::Type::DateTime.new.deserialize(oldest)
    set_pagination(@total, per_page: ReviewBatch::MAX)
    @queue_params = @review_filters.params.merge(page: (@page if @page > 1)).compact
    @reviews = pending.includes(:member, :forum, :photo_headers).order(:id).offset(@offset).limit(ReviewBatch::MAX)
  end

  def selection
    return forbidden if forum_access.ids_for(:moderate).empty? && !forum_access.owner?
    @batch = ReviewBatch.new(current_member, params[:ids], params[:decision], filters: @review_filters.params)
  rescue ReviewBatch::Changed
    redirect_to post_reviews_path(@queue_params), alert: I18n.t("spam_staff.queue.choose", limit: ReviewBatch::MAX), status: :see_other
  end

  def decide
    return forbidden if forum_access.ids_for(:moderate).empty? && !forum_access.owner?
    reason = params[:reason].is_a?(String) ? params[:reason] : ""
    count = ReviewBatch.commit!(current_member, params[:token], reason, filters: @review_filters.params)
    redirect_to post_reviews_path(@queue_params), notice: I18n.t("spam_staff.queue.reviewed", count: count), status: :see_other
  rescue ReviewBatch::Changed, ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid, ForumWrite::Forbidden
    redirect_to post_reviews_path(@queue_params), alert: I18n.t("spam_staff.queue.changed"), status: :see_other
  rescue PostingPolicy::Blocked => error
    redirect_to post_reviews_path(@queue_params), alert: I18n.t("spam_staff.queue.blocked", message: error.message), status: :see_other
  end

  def mine
    submissions = PostReview.status_for(current_member)
    set_pagination(submissions.count, per_page: 25)
    @reviews = submissions.includes(:forum, :photo_headers).order(id: :desc).offset(@offset).limit(25)
    @pending_recovery = {}
    @reviews.reject(&:decision?).each do |pending|
      next unless forum_access.allowed?(pending.forum_id, :read)
      topic = Topic.visible_to(current_member).find_by(id: pending.topic_id, forum_id: pending.forum_id)
      destination = pending.draft_destination(current_member)
      @pending_recovery[pending.id] = { topic: topic, destination: destination,
        working: destination && Draft.working.exists?(member: current_member, destination: destination) }
    end
    @published_ids = Post.visible_to(current_member).where(id: @reviews.map(&:post_id)).pluck(:id).to_set
  end

  def withdraw
    review = PostReview.status_for(current_member).pending.find(params[:id])
    review.withdraw!(current_member)
    redirect_to my_submissions_path, notice: I18n.t("ui.submission_withdrawn"), status: :see_other
  end

  def recover
    review = PostReview.status_for(current_member).pending.find(params[:id])
    review.withdraw!(current_member, keep_draft: true)
    destination = review.topic_id ? topic_path(review.topic_id, anchor: "reply") : new_forum_topic_path(review.forum_id)
    redirect_to destination, notice: t("ui.submission_recovered"), status: :see_other
  rescue Composition::Conflict, ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
    redirect_to my_submissions_path, alert: t("ui.submission_conflict"), status: :see_other
  end

  def update
    review = @review_filters.apply(PostReview.queue_for(current_member)).find(params[:id])
    reason = params[:reason].is_a?(String) ? params[:reason] : ""
    review.decide!(current_member, params[:decision], reason)
    redirect_to post_reviews_path(@queue_params), notice: I18n.t("spam_staff.queue.recorded"), status: :see_other
  rescue PostingPolicy::Blocked => error
    redirect_to post_reviews_path(@queue_params), alert: error.message, status: :see_other
  end

  private

  def queue_context
    @review_filters = Moderation::PendingFilters.new(current_member, params)
    @queue_params = @review_filters.params
    page = params[:page].to_s
    @queue_params[:page] = page if page.match?(/\A[1-9]\d{0,17}\z/) && page != "1"
  end
end
