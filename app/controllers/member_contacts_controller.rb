class MemberContactsController < ApplicationController
  PAGE_SIZE = 20

  before_action :require_member

  def index
    scope = MemberContact.where(member: current_member).joins(:peer).order(Arel.sql("LOWER(members.name)"), :peer_id)
    set_pagination(scope.count, per_page: PAGE_SIZE)
    @contacts = scope.preload(:peer).offset(@offset).limit(PAGE_SIZE).to_a
    peer_ids = @contacts.map(&:peer_id)
    @profiles = Member.attributed.where(id: peer_ids).ids.to_set
    @message_recipients = Set.new
    return if board_config.read_only? || first_post_review_required?

    blocked = MessageBlock.where(member: current_member, blocked_id: peer_ids).pluck(:blocked_id)
    blocked += MessageBlock.where(member_id: peer_ids, blocked: current_member).pluck(:member_id)
    @message_recipients = @contacts.filter_map do |contact|
      contact.peer_id if @profiles.include?(contact.peer_id) && contact.peer.accepts_private_messages? && !blocked.include?(contact.peer_id)
    end.to_set
  end

  def update
    contact = MemberContact.add!(current_member, params[:id])
    redirect_to member_path(contact.peer), status: :see_other, notice: t("contacts.added")
  end

  def destroy
    peer_id = params.expect(:id)
    MemberContact.remove!(current_member, peer_id)
    destination = if params[:from] == "profile" && Member.attributed.exists?(id: peer_id)
      member_path(peer_id)
    else
      member_contacts_path(page: params[:page])
    end
    redirect_to destination, status: :see_other, notice: t("contacts.removed")
  end
end
