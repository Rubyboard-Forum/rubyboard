class PostAttachmentsController < ApplicationController
  include AttachmentDownload
  include FileDownloadCounting

  def show
    scope = PostAttachment.readable_by(current_member).where(post_id: params[:post_id])
    file = scope.find(params[:id])
    send_attachment(file)
    record_file_download(scope, file.id)
  end
end
