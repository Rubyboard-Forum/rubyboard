class MessageReportsController < ApplicationController
  before_action :require_member
  before_action :require_staff, except: %i[new create mine]
  rate_limit to: 10, within: 10.minutes, only: :create, by: -> { current_member.id }

  def new
    @message, @reference, = MessageReport.source_for(current_member, params[:message_id].to_s,
      imported_recipient_id: params[:imported_recipient_id].to_s)
    @back_path = @message.is_a?(ImportedMessage) ? imported_message_path(@message) : conversation_path(@message.sender_id)
    @reviewer_available = MessageReport.independent_reviewer?(current_member, @message.sender)
  end

  def create
    report = MessageReport.submit!(current_member, params[:message_id].to_s, params[:category].to_s,
      imported_recipient_id: params[:imported_recipient_id].to_s)
    destination = report.imported_recipient_id ? imported_messages_path : conversation_path(report.author_id)
    redirect_to destination, status: :see_other, notice: I18n.t("ui.message_reported")
  rescue ActiveRecord::RecordInvalid
    new
    flash.now[:alert] = I18n.t("ui.choose_report_reason")
    render :new, status: :unprocessable_content
  rescue MessageReport::NoReviewer => error
    new
    flash.now[:alert] = error.message
    render :new, status: :unprocessable_content
  end

  def mine
    scope = MessageReport.available.where(reporter: current_member)
    set_pagination(scope.count, per_page: 20)
    @reports = scope.order(id: :desc).preload(:author).offset(@offset).limit(20)
  end

  def index
    scope = MessageReport.reviewable_by(current_member)
    @closed = params[:queue] == "closed"
    scope = @closed ? scope.where.not(resolved_at: nil).order(id: :desc) : scope.where(resolved_at: nil).order(:id)
    set_pagination(scope.count, per_page: 20)
    @reports = scope.preload(:reporter, :author).offset(@offset).limit(20)
  end

  def show
    @report = MessageReport.reviewable_by(current_member).find(params[:id])
  end

  def update
    MessageReport.resolve!(current_member, params[:id], params[:outcome].to_s)
    redirect_to message_reports_path, status: :see_other, notice: t("private_account_flow.report.closed_notice")
  rescue ActiveRecord::RecordInvalid
    redirect_to message_report_path(params[:id]), status: :see_other, alert: t("private_account_flow.report.invalid_outcome")
  end
end
