class ImportedInboxRecordsController < ApplicationController
  PAGE_SIZE = 16

  before_action :require_member
  before_action :load_archive

  def index
    set_pagination(@archive.count, per_page: PAGE_SIZE)
    @records = @archive.order(id: :desc).offset(@offset).limit(PAGE_SIZE)
  end

  def show
    @record = @archive.find(params[:id])
  end

  def destroy
    current_member.with_lock do
      raise ForumWrite::Forbidden unless current_member.login_allowed?
      @record = @archive.lock.find(params[:id])
      if params[:confirm] == "1"
        @record.destroy!
      else
        @confirm_error = true
      end
    end
    return render :show, status: :unprocessable_content if @confirm_error
    redirect_to imported_inbox_records_path, status: :see_other, notice: t("earlier_inbox.removed")
  end

  private

  def load_archive
    response.headers["Cache-Control"] = "private, no-store"
    @archive = ImportedInboxRecord.owned_by(current_member).preload(:peer)
  end
end
