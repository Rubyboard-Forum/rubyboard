class MessageCopiesController < ApplicationController
  before_action :require_member
  before_action :load_copy

  def show
  end

  def destroy
    unless params[:confirm] == "1"
      @confirm_error = true
      return render :show, status: :unprocessable_content
    end
    @copy.remove!
    redirect_to destination, status: :see_other, notice: t("message_copy.removed")
  end

  private

  def load_copy
    response.headers["Cache-Control"] = "private, no-store"
    @copy = MessageCopy.new(current_member, params[:side], params[:id])
    @message = @copy.message
    @back = if @copy.direct?
      conversation_path(@message.peer_for(current_member))
    else
      imported_message_path(@message, folder: @copy.side)
    end
  end

  def destination
    return imported_messages_path unless @copy.direct?
    peer = @message.peer_for(current_member)
    PrivateMessage.between(current_member, peer).exists? ? conversation_path(peer) : conversations_path
  end
end
