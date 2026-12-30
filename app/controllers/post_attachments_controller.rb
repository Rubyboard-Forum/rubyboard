class PostAttachmentsController < ApplicationController
  include AttachmentDownload

  def show
    scope = PostAttachment.readable_by(current_member).where(post_id: params[:post_id])
    file = scope.find(params[:id])
    send_attachment(file, count_scope: scope)
  end
end
