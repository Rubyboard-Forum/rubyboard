class MailThreadRootsController < ApplicationController
  before_action :require_member

  # Resolve the original child again so a stale link cannot outlive either
  # retained copy. Only the ordinary destination page can mark mail open.
  def show
    response.headers["Cache-Control"] = "private, no-store"
    model = params[:kind] == "message" ? PrivateMessage : ImportedMessage
    child = model.retained_by(current_member).select(:id).find(params[:id])
    root = MailThreadLink.roots_for([child], member: current_member)[child]
    raise ActiveRecord::RecordNotFound unless root

    if root.is_a?(PrivateMessage)
      peer_id = root.sender_id == current_member.id ? root.recipient_id : root.sender_id
      scope = PrivateMessage.between(current_member, peer_id)
      raise ActiveRecord::RecordNotFound unless scope.exists?(root.id)
      page = scope.where(id: ...root.id).count / ConversationsController::PAGE_SIZE + 1
      redirect_to conversation_path(peer_id, page: page, anchor: "message-#{root.id}")
    else
      redirect_to imported_message_path(root)
    end
  end
end
