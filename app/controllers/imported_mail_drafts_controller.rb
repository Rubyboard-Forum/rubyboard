class ImportedMailDraftsController < ApplicationController
  before_action :require_member
  before_action :load_drafts

  def index
    set_pagination(@drafts.count, per_page: 20)
    @drafts = @drafts.select(:id, :subject, :created_at, :expires_at)
      .order(created_at: :desc, id: :desc).offset(@offset).limit(20)
  end

  def show
    @draft = @drafts.find(params[:id])
    @recipients = @draft.named_recipients
  end

  def destroy
    current_member.with_lock do
      raise ForumWrite::Forbidden unless current_member.login_allowed?
      @draft = ImportedMailDraft.owned_by(current_member).lock.find(params[:id])
      if params[:confirm] == "1"
        @draft.destroy!
      else
        @recipients = @draft.named_recipients
        @confirm_error = true
      end
    end
    return render :show, status: :unprocessable_content if @confirm_error

    redirect_to imported_mail_drafts_path(page: @draft_page), status: :see_other, notice: t("imported_mail.draft_discarded")
  end

  private

  def load_drafts
    response.headers["Cache-Control"] = "private, no-store"
    @drafts = ImportedMailDraft.owned_by(current_member)
    page = params[:page]
    if page.is_a?(String) && /\A[1-9][0-9]{0,9}\z/.match?(page) && page.to_i.between?(2, 2**32 - 1)
      @draft_page = page.to_i
    end
  end
end
