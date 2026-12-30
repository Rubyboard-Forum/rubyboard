class Admin::SanctionsController < Admin::BaseController
  before_action :load_target, except: :index

  def index
    accounts = Member.directory.where(role: "member").where.not(password_digest: nil)
    @suggestions = accounts.order(:name).limit(100).pluck(:name)
    @page = params[:page].to_s.to_i.clamp(1, 100_000)
    @active = accounts.restricted.order(suspended_at: :desc, id: :desc).offset((@page - 1) * 25).limit(26).to_a
    return if params[:member_name].blank?

    member = accounts.find_by("LOWER(name) = ?", params[:member_name].to_s.strip.downcase)
    return redirect_to admin_sanction_path(member) if member

    flash.now[:alert] = t("moderation_forms.choose_account")
    render :index, status: :unprocessable_content
  end

  def show
    @revision = Sanction.revision(@target)
    @page = params[:page].to_s.to_i.clamp(1, 100_000)
    @events = @target.sanctions.includes(:actor).order(id: :desc).offset((@page - 1) * 25).limit(26).to_a
  end

  def apply
    record(lift: false)
  end

  def lift
    record(lift: true)
  end

  private

  def load_target
    @target = Member.directory.where.not(password_digest: nil).find(params[:id])
    forbidden if @target.staff?
  end

  def record(lift:)
    event = Sanction.record!(actor: current_member, member: @target, revision: params[:revision], lift: lift,
      duration: params[:duration], confirm_name: params[:confirm_name], reason: (params[:reason] if params[:reason].is_a?(String)))
    redirect_to admin_sanction_path(@target), status: :see_other, notice: t("moderation_forms.account_updated", label: t("moderation_forms.sanction_kind.#{event.kind}"))
  rescue Sanction::Conflict
    flash.now[:alert] = t("moderation_forms.account_changed")
    show
    render :show, status: :conflict
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    show
    render :show, status: :unprocessable_content
  end
end
