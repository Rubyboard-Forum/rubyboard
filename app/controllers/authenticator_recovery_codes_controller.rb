class AuthenticatorRecoveryCodesController < ApplicationController
  before_action :require_member
  before_action :require_enrolled_owner
  before_action :require_html
  rate_limit to: 5, within: 5.minutes, only: :create, name: "owner", by: -> { current_member.id }, with: :slow_down
  rate_limit to: 15, within: 5.minutes, only: :create, name: "ip", with: :slow_down

  def show
    @remaining = current_member.otp_recovery_digests.size
  end

  def create
    credentials = request.request_parameters
    @recovery_codes = current_member.rotate_authenticator_recovery_codes!(password: credentials["current_password"],
      code: credentials["otp_code"], login: current_login)
    unless @recovery_codes
      flash.now[:alert] = I18n.t("account_flow.authenticator_recovery.invalid")
      show
      return render :show, status: :unprocessable_content
    end

    response.headers["Cache-Control"] = "private, no-store"
    response.headers["Referrer-Policy"] = "no-referrer"
    render :codes, layout: "recovery_codes"
  end

  private

  def require_enrolled_owner
    forbidden unless current_member.staff? && current_member.two_factor_enabled?
  end

  def require_html
    head :not_acceptable unless accepts_html?
  end

  def slow_down
    response.headers["Retry-After"] = "300"
    flash.now[:alert] = I18n.t("account_flow.authenticator_recovery.limited")
    show
    render :show, status: :too_many_requests
  end
end
