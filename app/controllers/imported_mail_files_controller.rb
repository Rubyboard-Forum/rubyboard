class ImportedMailFilesController < ApplicationController
  include AttachmentDownload
  before_action :require_member

  def show
    letters = ImportedMessage.mailbox(current_member).where(id: params[:imported_message_id])
    scope = ImportedMailFile.released.where(imported_message_id: letters.select(:id))
    file = scope.find(params[:id])
    send_attachment(file, count_scope: scope)
  end
end
