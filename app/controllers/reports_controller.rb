class ReportsController < ApplicationController
  PAGE_SIZE = 20

  before_action :require_member
  before_action :load_warning, only: %i[appeal read]
  rate_limit to: 10, within: 10.minutes, only: :create, by: -> { current_member.id }

  def index
    @reviewers = Report::Reviewers.new
    submitted = Report.reported_by(current_member)
    warnings = Report.warnings_for(current_member)
    scope = Report.where(id: submitted.select(:id)).or(Report.where(id: warnings.select(:id)))
    set_pagination(scope.count, per_page: PAGE_SIZE)
    # A reporter should never see when the author read or appealed a warning.
    activity = Arel.sql("CASE WHEN author_id = ? THEN updated_at ELSE created_at END DESC", current_member.id)
    @reports = scope.preload(:forum, :resolution, :appeal, :historical_reopening).order(activity, id: :desc)
      .offset(@offset).limit(PAGE_SIZE)
    @live = Post.visible_to(current_member).joins(:topic).where(id: @reports.map(&:post_id)).pluck(:id, "topics.forum_id").to_h
  end

  def new
    @post = Post.visible_to(current_member).find(params[:post_id])
    raise ForumWrite::Forbidden if @post.member_id == current_member.id
    @forum = @post.topic.forum
    @reviewer_available = Report::Reviewers.new.available?(@forum, reporter_id: current_member.id, author_id: @post.member_id)
    prepare_reasons
  end

  def create
    Report.submit!(current_member, params[:post_id], category: params[:category].to_s,
      details: report_details.strip, revision: params[:post_revision])
    redirect_to reports_path, notice: t("ui.report_received"), status: :see_other
  rescue Report::ChangedReason, ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.is_a?(Report::ChangedReason) ? error.message : error.record.errors.full_messages.to_sentence
    new
    render :new, status: :unprocessable_content
  rescue Report::Conflict => error
    redirect_to reports_path, alert: error.message, status: :see_other
  end

  def appeal
    @warning.appeal_warning!(current_member, params[:appeal_statement].to_s.strip)
    redirect_to reports_path, notice: t("ui.appeal_received"), status: :see_other
  rescue Report::Conflict, ActiveRecord::RecordInvalid => error
    message = error.is_a?(Report::Conflict) ? error.message : error.record.errors.full_messages.to_sentence
    redirect_to reports_path, alert: message, status: :see_other
  end

  def read
    @warning.read_warning!(current_member)
    redirect_to reports_path, notice: t("moderation_case.notices.warning_read"), status: :see_other
  end

  private

  def report_details
    params[:report_details].is_a?(String) ? params[:report_details] : ""
  end

  def prepare_reasons
    standard = Report::CATEGORIES.keys.map { |key| [t("ui.report_categories.#{key}"), key] }
    available = ReportReason.available.to_a
    @details_hint = available.any?(&:require_details?)
    custom = available.map do |choice|
      label = choice.require_details? ? "* #{choice.label}" : choice.label
      [label, choice.selector]
    end
    @selection = params[:category] if standard.rassoc(params[:category]) || custom.rassoc(params[:category])
    @details = report_details
    @details_label = t(custom.empty? ? "ui.report_details" : "custom_post_reasons.details")
    @reason_options = if custom.empty?
      standard
    else
      [[t("custom_post_reasons.standard"), standard], [t("custom_post_reasons.custom"), custom]]
    end
  end

  def load_warning
    @warning = Report.warnings_for(current_member).find(params[:id])
  end
end
