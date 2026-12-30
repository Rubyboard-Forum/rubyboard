class ModerationEventsController < ApplicationController
  PAGE_SIZE = 30
  before_action :require_member

  def index
    forum_ids = forum_access.ids_for(:moderate)
    return forbidden unless forum_access.owner? || forum_ids.any?

    @log_filters = Moderation::LogFilters.new(params)
    @hidden = @log_filters.hidden?
    @filters = @log_filters.filters
    visible = ModerationEvent.visible_to(current_member)
    @forums = Forum.in_board_order.where(id: forum_ids).pluck(:name, :id)
    @actions = visible.distinct.pluck(:action).select { |action| Moderation::LogFilters::ACTION.match?(action) }.sort
    scope = @log_filters.apply(visible, forum_ids: forum_ids)
    set_pagination(scope.count, per_page: PAGE_SIZE)
    @events = scope.order(id: :desc).preload(:forum, :related_forum, :actor)
      .offset(@offset).limit(PAGE_SIZE).to_a
    @log_context = if @filters.any? || @page > 1
      @log_filters.context_params(page: @page)
    else
      {}
    end

    # Only the event responsible for a currently hidden post can restore it.
    posts = Post.removed.where(removal_event_id: @events.map(&:id)).joins(:topic)
      .where(topics: { forum_id: forum_ids }).preload(:topic)
    posts = posts.where(topics: { board_pin: false }) unless forum_access.owner?
    @restorable = posts.index_by(&:removal_event_id)
    @batch_ids = SpamCleanupItem.where(moderation_event_id: @events.map(&:id),
      spam_cleanup_batch_id: SpamCleanupBatch.visible_to(current_member).select(:id))
      .pluck(:moderation_event_id, :spam_cleanup_batch_id).to_h

    # A report about this exact post and original forum is contextual. An
    # action may have had a different cause, and not every reviewer can
    # see every report. Show only the latest case the reader may review.
    post_events = @events.select { |event| event.target_type == "Post" }
    @report_ids = Report.reviewable_by(current_member).where(post_id: post_events.map(&:target_id),
      forum_id: post_events.map(&:forum_id)).group(:forum_id, :post_id).maximum(:id)
  end
end
