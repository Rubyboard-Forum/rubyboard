class Admin::HistoricalReportsController < Admin::BaseController
  before_action :load_source

  def index
    set_pagination(@review.scope.count, per_page: HistoricalReportReview::LIMIT)
    @entries = @review.entries(@review.scope.recent.offset(@offset).limit(HistoricalReportReview::LIMIT))
  end

  def preview
    @entries = @review.selection(params[:records])
    @page = Pagination.new(@review.scope.count, per_page: HistoricalReportReview::LIMIT, requested: params[:page]).page
    @approval = @review.token(@entries, page: @page)
  rescue HistoricalReportReview::Conflict => error
    redirect_to admin_historical_reports_path(@source, page: params[:page]), status: :see_other, alert: error.message
  end

  def create
    count, page = @review.reopen!(params[:approval], confirmed: params[:confirmed])
    redirect_to admin_historical_reports_path(@source, page: page), status: :see_other,
      notice: t("historical_reports.reopened", count: count)
  rescue HistoricalReportReview::Conflict => error
    redirect_to admin_historical_reports_path(@source), status: :see_other, alert: error.message
  end

  private

  def load_source
    @source = params[:source]
    raise ActiveRecord::RecordNotFound unless ImportReference.exists?(source: @source, kind: "forum")
    response.headers["Cache-Control"] = "private, no-store"
    @review = HistoricalReportReview.new(@source, current_member)
  end
end
