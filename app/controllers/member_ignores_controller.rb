class MemberIgnoresController < ApplicationController
  before_action :require_member

  def update
    peer = Member.directory.find(params[:id])
    return forbidden if peer == current_member || peer.staff?

    current_member.with_lock do
      raise ForumWrite::Forbidden unless current_member.login_allowed?
      MemberIgnore.find_or_create_by!(member: current_member, ignored: peer)
    end
    redirect_to member_path(peer), status: :see_other, notice: I18n.t("ui.post_ignore_saved")
  end

  def destroy
    MemberIgnore.where(member: current_member, ignored_id: params[:id]).delete_all
    pages = Pagination.return_pages(params, :page, :ignored_page)
    redirect_to message_blocks_path(pages), status: :see_other, notice: I18n.t("ui.post_ignore_removed")
  end
end
