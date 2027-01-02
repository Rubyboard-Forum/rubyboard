class RegistrationsController < ApplicationController
  before_action :redirect_signed_in
  rate_limit to: 15, within: 5.minutes, only: :create

  def new
    return unless params.key?(:token)

    @invitation = Invitation.for_token(params[:token])
    invalid_link unless @invitation
  end

  def create
    @name = params[:name].to_s.strip
    SpamProtection.check_registration!(request.remote_ip, params[:registration_note])
    credentials = { name: @name, password: submitted_secret(:password),
                    password_confirmation: submitted_secret(:password_confirmation), locale: I18n.locale.to_s }

    notice = Member.transaction do
      PostingPolicy.check_open!
      RegistrationSetting.lock.find_by(id: 1) if params.key?(:invitation_code)
      mode = Member.registration_mode
      if !params.key?(:token) && RegistrationSetting::EMAIL_LESS.include?(mode)
        if RegistrationSetting.code_only?(mode)
          InvitationCode.consume!(submitted_secret(:invitation_code))
        elsif params.key?(:invitation_code)
          raise InvitationCode::Invalid
        end
        pending = RegistrationSetting.approval?(mode)
        fields = request.request_parameters
        answer = RegistrationAnswer.for_signup(mode: mode, revision: fields["question_revision"],
          answer: fields["application_answer"])
        member = RegistrationCount.register!(**credentials, email_less_status: pending ? "pending" : "active")
        answer&.update!(member: member)
        message = if pending
          I18n.t("account_flow.registration.pending_notice")
        else
          I18n.t("account_flow.registration.created_notice")
        end
      else
        @invitation = Invitation.lock.for_token(params[:token])
        return invalid_link unless @invitation

        SpamProtection.check_signup_email!(@invitation.email) unless @invitation.inviter_id
        member = @invitation.accept!(**credentials)
        message = I18n.t("account_flow.registration.verified_notice")
      end
      if params[:save_recovery_codes] == "1"
        @password_recovery_codes = member.issue_password_recovery_codes!
        @member_name = member.name
      end
      message
    end
    if @password_recovery_codes
      @continue_path = new_session_path
      @recovery_notice = notice
      render "password_recovery_codes/codes", layout: "recovery_codes"
    else
      redirect_to new_session_path, notice: notice, status: :see_other
    end
  rescue SpamProtection::Blocked => error
    SpamActivity.record!("registration", error.signal) if %w[email_domain reserved_name].include?(error.signal)
    @invitation = Invitation.for_token(params[:token]) if params.key?(:token)
    flash.now[:alert] = error.message
    if error.signal == "signup_rate"
      response.set_header("Retry-After", "600")
      render :new, status: :too_many_requests
    else
      render :new, status: :unprocessable_content
    end
  rescue InvitationCode::Invalid
    flash.now[:alert] = t("club_invites.invalid_code")
    render :new, status: :unprocessable_content
  rescue RegistrationAnswer::ChangedQuestion
    flash.now[:alert] = t("signup_review.prompt_changed")
    render :new, status: :unprocessable_content
  rescue RegistrationCount::Full
    render :new, status: :unprocessable_content
  rescue ActiveRecord::RecordInvalid => error
    return invalid_link if error.record.errors.include?(:email)
    flash.now[:alert] = if error.record.is_a?(RegistrationAnswer)
      t("signup_review.invalid_answer", max: RegistrationAnswer::MAX_LENGTH)
    else
      error.record.errors.full_messages.to_sentence
    end
    render :new, status: :unprocessable_content
  rescue ActiveRecord::RecordNotUnique
    flash.now[:alert] = I18n.t("account_flow.registration.duplicate")
    render :new, status: :unprocessable_content
  end

  private

  def invalid_link
    redirect_to new_registration_path, alert: I18n.t("account_flow.password.invalid_link"), status: :see_other
  end
end
