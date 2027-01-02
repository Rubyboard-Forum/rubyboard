class VerificationsController < ApplicationController
  before_action :redirect_signed_in
  rate_limit to: 10, within: 10.minutes, only: :create, scope: "account_mail", name: "ip"
  rate_limit to: 3, within: 10.minutes, only: :create, scope: "account_mail", name: "address",
             by: -> { AccountMailAttempt.request_key(request.remote_ip, email) }

  def new
  end

  def create
    PostingPolicy.check_open!
    if Member.registration_mode != "open" || RegistrationCount.full?
      return redirect_to new_registration_path, status: :see_other
    end

    SpamProtection.check_registration!(request.remote_ip, params[:registration_note])
    SpamProtection.check_signup_email!(email)
    unless Member.exists?(email: email)
      AccountMailer.send_invitation(email, remote_ip: request.remote_ip)
    end
    redirect_to new_verification_path, status: :see_other
  rescue SpamProtection::Blocked => error
    SpamActivity.record!("registration", error.signal) if error.signal == "email_domain"
    if error.signal == "signup_rate"
      response.set_header("Retry-After", "600")
      render plain: error.message, status: :too_many_requests
    else
      redirect_to new_registration_path, alert: error.message, status: :see_other
    end
  rescue Invitation::RegistrationDisabled, RegistrationCount::Full
    redirect_to new_registration_path, status: :see_other
  rescue ActiveRecord::RecordInvalid
    redirect_to new_registration_path, alert: I18n.t("account_flow.verification.invalid_email"), status: :see_other
  rescue ActiveRecord::RecordNotUnique, AccountMailAttempt::Blocked
    redirect_to new_verification_path, status: :see_other
  end

  private

  def email
    params[:email].to_s.strip.downcase
  end
end
