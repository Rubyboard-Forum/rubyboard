class RegistrationSettingsController < ApplicationController
  before_action :require_staff

  def show
    load_settings
  end

  def update
    return forbidden if RegistrationSetting.managed?
    mode = params[:mode]
    question = params.fetch(:approval_question, :unchanged)
    return invalid_settings(:invalid_mode) unless RegistrationSetting.available.key?(mode)
    unless question == :unchanged || question.is_a?(String)
      return invalid_settings(:invalid_question)
    end

    RegistrationSetting.configure!(mode, daily_limit: params.fetch(:daily_limit, :unchanged),
      approval_question: question)
    redirect_to registration_settings_path, notice: t("signup_review.saved"), status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    invalid_settings(error.record.errors.include?(:approval_question) ? :invalid_question : :invalid_limit)
  end

  def approve
    review do |member|
      member.update!(email_less_status: "active")
      RegistrationAnswer.where(member: member).delete_all if RegistrationSetting.supports_questions?
      t("signup_review.approved", name: member.name)
    end
  end

  def reject
    review do |member|
      member.destroy!
      t("signup_review.declined", name: member.name)
    end
  end

  private

  def load_settings
    @mode = Member.registration_mode
    @daily_limit = RegistrationSetting.daily_limit
    @question = RegistrationSetting.approval_question
    @used = RegistrationCount.used
    pending = Member.pending_registration
    @pending_count = pending.count
    set_pagination(@pending_count, per_page: 50)
    @pending = pending.order(:id).offset(@offset).limit(50)
    @answers = if RegistrationSetting.supports_questions?
      RegistrationAnswer.where(member_id: @pending.map(&:id)).index_by(&:member_id)
    else
      {}
    end
  end

  def invalid_settings(reason)
    flash.now[:alert] = t("signup_review.#{reason}", max: RegistrationSetting::MAX_QUESTION_LENGTH)
    load_settings
    @mode = params[:mode] if RegistrationSetting.available.key?(params[:mode])
    @question = params[:approval_question] if params[:approval_question].is_a?(String)
    @entered_limit = params[:daily_limit] if params[:daily_limit].is_a?(String)
    render :show, status: :unprocessable_content
  end

  def review
    notice = Member.transaction do
      member = Member.pending_registration.lock.find(params[:id])
      yield member
    end
    page = params[:page].to_s.to_i
    redirect_to registration_settings_path(page: (page if page > 1)), notice: notice, status: :see_other
  end
end
