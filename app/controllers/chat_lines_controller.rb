class ChatLinesController < ApplicationController
  before_action :require_member
  before_action :load_room
  rate_limit to: 25, within: 1.minute, only: :create
  rescue_from PostingPolicy::Blocked, ActiveRecord::RecordInvalid do |error|
    if request.xhr?
      render plain: error.message, status: :unprocessable_content
    else
      redirect_to root_path(anchor: "room-#{@room.id}"), alert: error.message, status: :see_other
    end
  end

  def index
    transcript = ChatTranscript.new(@room, current_member)
    response.headers["ETag"] = transcript.etag
    return head :not_modified if request.fresh?(response)

    render partial: "chat_lines/log", locals: { room: @room, lines: transcript.lines }
  end

  def create
    ChatLine.publish!(@room, current_member, params[:body].to_s.strip)
    finished
  end

  def destroy
    line = @room.chat_lines.find(params[:id])
    return forbidden unless current_member.staff? || current_member.id == line.member_id
    line.destroy!
    finished
  end

  private

  def load_room
    @room = BoardExtension.enabled.plugins.find(params[:room_id])
    raise ActiveRecord::RecordNotFound unless @room.chat? && @room.visible_to?(current_member)
  end

  def finished
    return head :no_content if request.xhr?
    redirect_to root_path(anchor: "room-#{@room.id}"), status: :see_other
  end
end
