class AccountClosuresController < ApplicationController
  before_action :require_member
  rate_limit to: 5, within: 10.minutes, only: :destroy, by: -> { current_member.id }

  def show
  end

  def destroy
    unless params[:acknowledge] == "1"
      flash.now[:alert] = I18n.t("account_flow.closure.acknowledge")
      return render :show, status: :unprocessable_content
    end
    AccountClosure.close!(current_member, login: current_login, password: submitted_secret(:current_password),
      confirmation: params[:confirm_name])
    remember_guest_language(I18n.locale.to_s)
    reset_session
    redirect_to root_path, notice: I18n.t("account_flow.closure.closed_notice"), status: :see_other
  rescue AccountClosure::Invalid => error
    flash.now[:alert] = error.message
    render :show, status: :unprocessable_content
  end
end
