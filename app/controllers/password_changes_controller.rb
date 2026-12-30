class PasswordChangesController < ApplicationController
  before_action :require_member
  rate_limit to: 6, within: 10.minutes, only: :update, by: -> { current_member.id }

  def edit
  end

  def update
    old_password = submitted_secret(:current_password)
    current_member.with_lock do
      unless current_member.sessions.active.exists?(current_login.id) &&
             current_member.matches_password?(old_password)
        return invalid(I18n.t("account_flow.password.current_invalid"))
      end

      return invalid(I18n.t("account_flow.password.different")) if old_password == submitted_secret(:password)
      current_member.update!(password: submitted_secret(:password),
                             password_confirmation: submitted_secret(:password_confirmation))
    end
    reset_session
    redirect_to new_session_path, notice: I18n.t("account_flow.password.changed"), status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    invalid(error.record.errors.full_messages.to_sentence)
  end

  private

  def invalid(message)
    flash.now[:alert] = message
    render :edit, status: :unprocessable_content
  end
end
