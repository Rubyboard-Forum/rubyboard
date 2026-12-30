class ArchiveClaimsController < ApplicationController
  before_action :redirect_signed_in
  rate_limit to: 10, within: 10.minutes, only: :create

  def new
  end

  def create
    member = ArchiveIdentity.claim!(submitted_secret(:claim_code).strip,
      submitted_secret(:password), submitted_secret(:password_confirmation))
    redirect_to new_session_path, status: :see_other,
      notice: t("private_account_flow.claim.restored", name: member.name)
  rescue ArchiveIdentity::Unavailable, ActiveRecord::RecordInvalid
    flash.now[:alert] = t("private_account_flow.claim.invalid")
    render :new, status: :unprocessable_content
  end
end
