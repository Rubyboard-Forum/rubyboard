class PasswordRecoveryCodesController < ApplicationController
  before_action :require_member
  rate_limit to: 5, within: 10.minutes, only: :create, by: -> { current_member.id }

  def show
    @remaining = current_member.password_recovery_digests.size
  end

  def create
    member = current_member
    member.with_lock do
      unless member.login_allowed? && member.sessions.active.exists?(current_login.id) &&
          member.matches_password?(submitted_secret(:current_password))
        flash.now[:alert] = I18n.t("account_flow.password.current_invalid")
        show
        return render :show, status: :unprocessable_content
      end
      @password_recovery_codes = member.issue_password_recovery_codes!
    end
    @member_name = member.name
    @continue_path = edit_profile_path
    render :codes, layout: "recovery_codes"
  end
end
