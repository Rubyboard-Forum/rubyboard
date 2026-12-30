class Moderation::ReportsController < ApplicationController
  QUEUES = %w[open available actionable appeals closed].freeze
  SORTABLE_QUEUES = %w[open available actionable].freeze
  PAGE_SIZE = 25

  # Carry only recognized queue choices. The report ID remains the route
  # destination, and the queue clamps stale page numbers when reopened.
  def self.queue_filters(queue:, sort:, page:, forum_id: nil)
    selected = QUEUES.include?(queue) ? queue : "open"
    filters = {}
    forum = Moderation::QueueForumFilter.canonical(forum_id)
    filters[:forum_id] = forum if forum
    filters[:queue] = selected unless selected == "open"
    filters[:sort] = "oldest" if SORTABLE_QUEUES.include?(selected) && sort == "oldest"
    number = page.to_s
    if /\A[1-9][0-9]{0,9}\z/.match?(number) && number.to_i.between?(2, 2**32 - 1)
      filters[:page] = number.to_i
    end
    filters
  end

  before_action :require_member
  before_action :require_moderator
  before_action :load_report, except: :index

  rescue_from Report::Conflict, ActiveRecord::RecordInvalid do |error|
    message = error.is_a?(Report::Conflict) ? error.message : error.record.errors.full_messages.to_sentence
    redirect_to moderation_report_path(@report, **@case_filters), status: :see_other, alert: message
  end

  def index
    @queue = QUEUES.include?(params[:queue]) ? params[:queue] : "open"
    @forum_filter = selected_forum
    scope = @forum_filter.apply(Report.reviewable_by(current_member))
    if params.key?(:report_number)
      report = report_by_number(scope)
      if report
        context = self.class.queue_filters(queue: @queue, sort: params[:sort], page: params[:page], forum_id: @forum_filter.value)
        return redirect_to moderation_report_path(report, **context)
      end
      @report_lookup_failed = true
      @report_number = params[:report_number].first(20) if params[:report_number].is_a?(String)
    end
    @forums = Forum.in_board_order.where(id: forum_access.ids_for(:moderate)).pluck(:name, :id)
    scope = case @queue
    when "available" then @forum_filter.invalid? ? scope : Report.actionable_reports_for(current_member, forum_id: @forum_filter.id)
    when "actionable" then @forum_filter.invalid? ? scope.pending_appeals : Report.actionable_appeals_for(current_member, forum_id: @forum_filter.id)
    when "appeals" then scope.pending_appeals
    when "closed" then scope.where.not(resolved_at: nil).where.not(id: Report.pending_appeals.select(:id))
    else scope.where(resolved_at: nil)
    end
    if @queue == "available" || (@forum_filter.specified? && @queue != "closed")
      column = %w[appeals actionable].include?(@queue) ? ReportAppeal.arel_table[:created_at] : Report.arel_table[:created_at]
      @total, oldest = scope.pick(Arel.star.count, column.minimum)
      @total = @total.to_i
      @oldest_waiting = ActiveRecord::Type::DateTime.new.deserialize(oldest)
    else
      @total = scope.count
    end
    set_pagination(@total, per_page: PAGE_SIZE)
    @sortable = SORTABLE_QUEUES.include?(@queue)
    @oldest_first = @sortable && params[:sort] == "oldest"
    @appeal_queue = %w[actionable appeals].include?(@queue)
    @case_filters = self.class.queue_filters(queue: @queue, sort: (@oldest_first ? "oldest" : nil), page: @page, forum_id: @forum_filter.value)
    @reports = ordered_reports(scope.preload(:forum, :assignee, :author, :historical_reopening)).offset(@offset).limit(PAGE_SIZE)
  end

  def show
    # Link only to a post still in its original forum. A moved or deleted
    # post leaves the original snapshot, never a link into another forum.
    @source = Post.with_removed.joins(:topic).where(topics: { forum_id: @report.forum_id }).find_by(id: @report.post_id)
    @events = @report.events.preload(:actor).order(:id)
  end

  def claim
    @report.claim!(current_member)
    back_to_case(t("moderation_case.notices.claimed"))
  end

  def release
    @report.release!(current_member)
    back_to_case(t("moderation_case.notices.released"))
  end

  def note
    @report.add_note!(current_member, params[:staff_note].to_s.strip)
    back_to_case(t("moderation_case.notices.note_added"))
  end

  def resolve
    @report.resolve!(current_member, disposition: params[:disposition].to_s, reason: params[:resolution_reason].to_s.strip)
    back_to_case(t("moderation_case.notices.closed"))
  end

  def review
    @report.review!(current_member, outcome: params[:outcome].to_s, reason: params[:review_reason].to_s.strip)
    back_to_case(t("moderation_case.notices.appeal_decided"))
  end

  private

  def report_by_number(scope)
    input = params[:report_number]
    return unless input.is_a?(String)

    match = /\A#?([1-9][0-9]{0,18})\z/.match(input.strip)
    return unless match && match[1].to_i < 2**63

    scope.find_by(id: match[1])
  end

  def ordered_reports(scope)
    direction = @oldest_first ? :asc : :desc
    if @appeal_queue
      scope.preload(:appeal).order(ReportAppeal.arel_table[:created_at].public_send(direction), id: direction)
    elsif %w[open available].include?(@queue)
      scope.order(created_at: direction, id: direction)
    else
      scope.order(id: :desc)
    end
  end

  def require_moderator
    forbidden if forum_access.ids_for(:moderate).empty? && !forum_access.owner?
  end

  def load_report
    @report = selected_forum.apply(Report.reviewable_by(current_member)).find(params[:id])
    @case_filters = self.class.queue_filters(queue: params[:queue], sort: params[:sort], page: params[:page], forum_id: params[:forum_id])
    @log_return = Moderation::LogFilters.from_context(params)
    if @log_return
      @case_filters.merge!(@log_return.context_params)
      @log_return_path = moderation_log_path(**@log_return.url_params)
    end
  end

  def selected_forum
    Moderation::QueueForumFilter.new(params[:forum_id], forum_ids: forum_access.ids_for(:moderate))
  end

  def back_to_case(notice)
    redirect_to moderation_report_path(@report, **@case_filters), notice: notice, status: :see_other
  end
end
