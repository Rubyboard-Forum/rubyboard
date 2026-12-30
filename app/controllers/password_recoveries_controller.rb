class PasswordRecoveriesController < ApplicationController
  before_action :redirect_signed_in
  rate_limit to: 10, within: 10.minutes, only: :create, name: "ip"
  rate_limit to: 5, within: 10.minutes, only: :create, name: "account",
    by: -> { Digest::SHA256.hexdigest(recovery_member ? "member:#{recovery_member.id}" : "unknown:#{member_name.downcase}") }

  def new
  end

  def create
    @member_name = member_name
    member = recovery_member
    unless member&.reset_password_with_code!(submitted_secret(:password_recovery_code),
      password: submitted_secret(:password), confirmation: submitted_secret(:password_confirmation))
      flash.now[:alert] = I18n.t("account_flow.password.invalid_code")
      return render :new, status: :unprocessable_content
    end

    reset_session
    redirect_to new_session_path, notice: I18n.t("account_flow.password.changed"), status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    render :new, status: :unprocessable_content
  end

  private

  def recovery_member
    return @recovery_member if defined?(@recovery_member)

    @recovery_member = Member.find_by_login(member_name)
  end

  def member_name
    params[:member_name].to_s.strip.first(254)
  end
end
