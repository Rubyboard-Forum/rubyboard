class InvitationsController < ApplicationController
  before_action :require_staff
  rate_limit to: 20, within: 10.minutes, only: :create, by: -> { current_member.id }

  def index
    if RegistrationSetting.code_only?
      codes = InvitationCode.active.order(created_at: :desc, id: :desc)
      set_pagination(codes.count, per_page: 50)
      @codes = codes.offset(@offset).limit(50)
      return render :codes
    end

    pending = Invitation.staff_issued.active.order(created_at: :desc, id: :desc)
    set_pagination(pending.count, per_page: 50)
    @invitations = pending.offset(@offset).limit(50)
  end

  def create
    unless RegistrationSetting::MAIL_ENABLED.include?(Member.registration_mode)
      return redirect_to invitations_path, alert: t("invite_desk.disabled"), status: :see_other
    end

    email = params[:email].to_s.strip.downcase
    if Rails.env.staging? && !email.match?(/\A[a-z0-9_.+-]+@example\.test\z/)
      return redirect_to invitations_path, alert: t("invite_desk.test_only"), status: :see_other
    end
    if Member.exists?(email: email)
      return redirect_to invitations_path, alert: t("invite_desk.existing"), status: :see_other
    end
    if AccountMailer.send_invitation(email, remote_ip: request.remote_ip, inviter: current_member)
      redirect_to invitations_path, notice: (Rails.env.staging? ? t("invite_desk.captured") : t("invite_desk.sent")), status: :see_other
    else
      redirect_to invitations_path, alert: t("invite_desk.failed"), status: :see_other
    end
  rescue AccountMailAttempt::Blocked
    redirect_to invitations_path, alert: t("invite_desk.limited"), status: :see_other
  rescue RegistrationCount::Full
    redirect_to invitations_path, status: :see_other
  rescue Invitation::RegistrationDisabled
    redirect_to invitations_path, alert: t("invite_desk.disabled"), status: :see_other
  rescue ActiveRecord::RecordInvalid
    redirect_to invitations_path, alert: t("invite_desk.invalid"), status: :see_other
  rescue ActiveRecord::RecordNotUnique
    redirect_to invitations_path, alert: t("invite_desk.duplicate"), status: :see_other
  end

  def destroy
    Invitation.staff_issued.find(params[:id]).destroy!
    page = params[:page].to_s.to_i
    redirect_to invitations_path(page: (page if page > 1)), notice: t("invite_desk.revoked"), status: :see_other
  end
end
