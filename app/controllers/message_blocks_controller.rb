class MessageBlocksController < ApplicationController
  before_action :require_member
  rate_limit to: 30, within: 10.minutes, only: :create, by: -> { current_member.id }

  def index
    ignored = MemberIgnore.where(member: current_member)
    ignored_pages = Pagination.new(ignored.count, per_page: 30, requested: params[:ignored_page])
    @ignored_page = ignored_pages.page
    @ignored_pages = ignored_pages.pages
    @ignored = ignored.preload(:ignored).order(id: :desc).offset(ignored_pages.offset).limit(30)
    scope = MessageBlock.where(member: current_member)
    set_pagination(scope.count, per_page: 30)
    @blocks = scope.preload(:blocked).order(id: :desc).offset(@offset).limit(30)
  end

  def create
    name = params[:blocked_name].to_s.strip
    peer = if params[:blocked_id].present?
      Member.directory.find_by(id: params[:blocked_id].to_s)
    elsif name.length.between?(2, 24)
      Member.directory.find_by("LOWER(name) = ?", name.downcase)
    end
    if !peer || peer == current_member || (peer.password_digest.blank? && !peer.demo_inbox?)
      redirect_to message_blocks_path, status: :see_other, alert: t("private_account_flow.block.invalid")
    else
      current_member.with_lock do
        raise ForumWrite::Forbidden unless current_member.login_allowed?
        MessageBlock.find_or_create_by!(member: current_member, blocked: peer)
      end
      redirect_to message_blocks_path, status: :see_other, notice: t("private_account_flow.block.added")
    end
  end

  def destroy
    MessageBlock.where(member: current_member, blocked_id: params[:id]).delete_all
    pages = Pagination.return_pages(params, :page, :ignored_page)
    redirect_to message_blocks_path(pages), status: :see_other, notice: t("private_account_flow.block.removed")
  end
end
