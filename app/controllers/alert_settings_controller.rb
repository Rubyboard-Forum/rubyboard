class AlertSettingsController < ApplicationController
  before_action :require_member

  def show
  end

  def update
    fields = ReadingPreferences::ALERT_FIELDS.values
    choices = params.expect(member: fields)
    unless fields.all? { |key| %w[0 1].include?(choices[key]) }
      raise ActionController::BadRequest
    end

    current_member.with_lock do
      raise ForumWrite::Forbidden unless current_member.login_allowed? && current_member.sessions.active.exists?(current_login.id)
      current_member.update!(choices)
    end
    redirect_to alerts_path, notice: t("ui.alert_settings_saved"), status: :see_other
  end
end
