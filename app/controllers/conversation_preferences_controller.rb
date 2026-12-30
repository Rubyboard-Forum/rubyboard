class ConversationPreferencesController < ApplicationController
  before_action :require_member
  around_action :with_conversation

  def archive
    ConversationArchive.find_or_create_by!(member: current_member, peer: @peer)
    redirect_to conversations_path, status: :see_other, notice: I18n.t("ui.archive_saved")
  end

  def unarchive
    ConversationArchive.where(member: current_member, peer: @peer).delete_all
    redirect_to conversation_path(@peer), status: :see_other, notice: I18n.t("ui.archive_removed")
  end

  def ignore
    return forbidden if @peer.staff?

    ConversationIgnore.find_or_create_by!(member: current_member, peer: @peer)
    redirect_to conversation_path(@peer), status: :see_other, notice: I18n.t("ui.ignore_saved")
  end

  def unignore
    ConversationIgnore.where(member: current_member, peer: @peer).delete_all
    redirect_to conversation_path(@peer), status: :see_other, notice: I18n.t("ui.ignore_removed")
  end

  private

  def with_conversation
    PrivateMessage.transaction do
      raise ForumWrite::Forbidden unless Member.lock.find(current_member.id).login_allowed?
      message = PrivateMessage.between(current_member, params[:id]).lock.first!
      @peer = message.peer_for(current_member)
      yield
    end
  end
end
