class Admin::InvitationCodesController < Admin::BaseController
  rate_limit to: 10, within: 10.minutes, only: :create, by: -> { current_member.id }

  def create
    fields = request.request_parameters
    unless fields["count"].to_s.match?(/\A\d{1,2}\z/) && fields["days"].to_s.match?(/\A\d{1,2}\z/)
      return invalid_request
    end

    @tickets = InvitationCode.issue!(inviter: current_member, count: fields["count"].to_i, days: fields["days"].to_i)
    response.headers["Referrer-Policy"] = "no-referrer"
    render :sheet, layout: "recovery_codes"
  rescue InvitationCode::InvalidBatch
    invalid_request
  rescue Invitation::RegistrationDisabled
    redirect_to registration_settings_path, alert: t("club_invites.disabled"), status: :see_other
  rescue InvitationCode::LimitReached
    redirect_to invitations_path, alert: t("club_invites.limit", max: InvitationCode::MAX_ACTIVE), status: :see_other
  rescue RegistrationCount::Full
    redirect_to invitations_path, status: :see_other
  end

  def destroy
    InvitationCode.find(params[:id]).destroy!
    page = params[:page].to_s.to_i
    redirect_to invitations_path(page: (page if page > 1)), notice: t("club_invites.revoked"), status: :see_other
  end

  private

  def invalid_request
    redirect_to invitations_path, alert: t("club_invites.invalid_batch", max: InvitationCode::MAX_BATCH), status: :see_other
  end
end
