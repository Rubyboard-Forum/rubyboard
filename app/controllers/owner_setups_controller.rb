class OwnerSetupsController < ApplicationController
  layout "installer"
  before_action :available
  rate_limit to: 8, within: 10.minutes, only: %i[verify create]

  def show
  end

  # A check grants no access. A user without JavaScript can submit the entire
  # form, and install! rechecks the code under the same lock as owner creation.
  def verify
    head @setup.valid_code?(submitted_secret(:token)) ? :no_content : :unprocessable_content
  end

  def create
    fields = request.request_parameters.slice("board_name", "tagline", "owner_name", "announcement_replies", "email_signup")
    raise ActionController::BadRequest unless fields.values.all?(String)
    %w[announcement_replies email_signup].each do |option|
      raise ActionController::BadRequest if fields.key?(option) && !%w[0 1].include?(fields[option])
    end

    @details = fields.symbolize_keys
    OwnerSetup.install!(@details.merge(token: submitted_secret(:token), password: submitted_secret(:password),
      password_confirmation: submitted_secret(:password_confirmation)))
    reset_session
    redirect_to new_session_path, notice: I18n.t("account_flow.setup.created"), status: :see_other
  rescue OwnerSetup::Invalid, ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.message
    render :show, status: :unprocessable_content
  end

  private

  def available
    @setup = OwnerSetup.find(1)
    raise ActiveRecord::RecordNotFound if Member.exists?
    @starter_announcement = StarterAnnouncement.initial_grant.exists?
    @details = {}
  end
end
