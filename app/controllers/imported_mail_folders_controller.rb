class ImportedMailFoldersController < ApplicationController
  before_action :require_member

  def destroy
    current_member.with_lock do
      raise ForumWrite::Forbidden unless current_member.login_allowed?
      folder = ImportedMailFolder.where(member: current_member, declared: true).lock.find(params[:id])
      # Check the whole mailbox again. An empty view may only be filtered.
      raise ActiveRecord::RecordNotFound if folder.filings.exists?
      folder.destroy!
    end
    redirect_to conversations_path, status: :see_other, notice: t("imported_mail.folder_removed")
  end
end
