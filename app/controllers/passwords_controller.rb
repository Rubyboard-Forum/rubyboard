class PasswordsController < ApplicationController
  before_action :redirect_signed_in
  before_action :require_mail_delivery, only: %i[new create]
  rate_limit to: 10, within: 10.minutes, only: :create, scope: "account_mail", name: "ip"
  rate_limit to: 3, within: 10.minutes, only: :create, scope: "account_mail", name: "address",
             by: -> { AccountMailAttempt.request_key(request.remote_ip, email) }
  rate_limit to: 15, within: 5.minutes, only: :update, name: "update"

  def new
  end

  def create
    member = Member.recoverable.find_by(email: email)
    AccountMailer.send_recovery(member, remote_ip: request.remote_ip)
    check_inbox
  rescue AccountMailAttempt::Blocked
    check_inbox
  end

  def edit
    invalid_link unless Member.recovery_for(params[:token])
  end

  def update
    Member.transaction do
      member = Member.lock.recovery_for(params[:token])
      return invalid_link unless member

      member.update!(password: submitted_secret(:password).presence,
                     password_confirmation: submitted_secret(:password_confirmation))
    end
    reset_session
    redirect_to new_session_path, notice: I18n.t("account_flow.password.changed"), status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    render :edit, status: :unprocessable_content
  end

  private

  def check_inbox
    redirect_to new_password_path, notice: I18n.t("account_flow.password.reset_sent"), status: :see_other
  end

  def require_mail_delivery
    return if AccountMailer.perform_deliveries

    redirect_to new_session_path, alert: I18n.t("account_flow.password.email_unavailable"), status: :see_other
  end

  def email
    params[:email].to_s.strip.downcase
  end

  def invalid_link
    redirect_to new_password_path, alert: I18n.t("account_flow.password.invalid_link"), status: :see_other
  end
end
