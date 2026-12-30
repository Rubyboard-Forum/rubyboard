class ConversationsController < ApplicationController
  PAGE_SIZE = 20

  before_action :require_member
  rate_limit to: 60, within: 10.minutes, only: %i[create reply], by: -> { current_member.id }

  def index
    @has_inbox_records = ImportedInboxRecord.owned_by(current_member).exists?
    @has_imported_drafts = ImportedMailDraft.owned_by(current_member).exists?
    @has_imported_mail = ImportedMessage.mailbox(current_member).exists? || ImportedMailFolder.visible_to(current_member).exists?
    @name = params[:name].to_s.strip.first(24)
    @unread_only = params[:unread] == "1"
    @archived = params[:archived] == "1"
    @filters = { name: @name, unread: ("1" if @unread_only), archived: ("1" if @archived) }.compact_blank
    scope = PrivateMessage.latest_for(current_member, name: @name, unread: @unread_only, archived: @archived)
    set_pagination(scope.count, per_page: PAGE_SIZE)
    @messages = scope.preload(:sender, :recipient).offset(@offset).limit(PAGE_SIZE)
    peers = @messages.map { |message| message.peer_for(current_member) }
    @ignored_peers = ConversationIgnore.peers_for(current_member).where(peer_id: peers.map(&:id)).pluck(:peer_id).to_set
    @unread_by_sender = PrivateMessage.unread_for(current_member).where(sender: peers)
      .group(:sender_id).pluck(:sender_id, Arel.sql("MIN(id)"), Arel.sql("COUNT(*)"))
      .to_h { |sender_id, first, count| [sender_id, { first: first, count: count }] }
    @pending = MessageReport.reviewable_by(current_member).where(resolved_at: nil).count if current_member.staff?
    @expiring_reports = MessageReport.expiring.where(reporter: current_member, resolved_at: nil).count
  end

  def new
    if params[:draft_id].present?
      response.headers["Cache-Control"] = "private, no-store"
      @draft = ImportedMailDraft.owned_by(current_member).find(params[:draft_id])
      if @draft.body.blank? || @draft.body.length > PrivateMessage::LENGTH_LIMIT || first_post_review_required? || board_config.read_only?
        return redirect_to imported_mail_draft_path(@draft)
      end
      @body = @draft.body
    elsif params[:recipient_id].present?
      @recipient = Member.directory.find(params[:recipient_id].to_s)
      raise ActiveRecord::RecordNotFound unless @recipient != current_member && @recipient.accepts_private_messages?
      @blocked = MessageBlock.exists?(member: current_member, blocked: @recipient)
      @has_history = PrivateMessage.between(current_member, @recipient).exists?
    end
    @key = SecureRandom.hex(16)
  end

  def create
    if params[:recipient_id].present?
      @recipient = Member.directory.find(params[:recipient_id].to_s)
      deliver(@recipient.id)
    else
      @to = params[:to].to_s.strip
      peer = Member.directory.find_by("LOWER(name) = ?", @to.downcase) if @to.length.between?(2, 24)
      deliver(peer&.id)
    end
  end

  def show
    scope = PrivateMessage.between(current_member, params[:id])
    raise ActiveRecord::RecordNotFound unless scope.exists?
    @peer = Member.find(params[:id])
    @archived = ConversationArchive.exists?(member: current_member, peer: @peer)
    @ignored = ConversationIgnore.peers_for(current_member).exists?(peer_id: @peer.id)
    @show_messages = !@ignored || params[:show_once] == "1"
    @blocked = MessageBlock.exists?(member: current_member, blocked: @peer)
    @key = SecureRandom.hex(16)
    unread = scope.where(recipient: current_member, read_at: nil)
    first = unread.minimum(:id) if params[:page].blank?
    total = scope.count
    default_page = first ? scope.where(id: ...first).count / PAGE_SIZE + 1 : :last
    set_pagination(total, per_page: PAGE_SIZE, default: default_page)
    @messages = scope.order(:id).offset(@offset).limit(PAGE_SIZE).to_a
    @mail_thread_roots = @show_messages ? MailThreadLink.roots_for(@messages, member: current_member) : {}
    unread.where(id: @messages.map(&:id)).update_all(read_at: Time.current) if @show_messages && reader_visit?
  end

  def reply
    @recipient = PrivateMessage.between(current_member, params[:id]).first!.peer_for(current_member)
    deliver(@recipient.id)
  end

  private

  def deliver(peer_id)
    @body = params[:body].to_s
    message = PrivateMessage.deliver!(current_member, peer_id, body: @body, key: params[:submission_key].to_s)
    redirect_to conversation_path(message.recipient_id, page: "last", anchor: "message-#{message.id}"), status: :see_other,
      notice: (message.recipient.demo_inbox? ? I18n.t("private_account_flow.message.demo_saved") : I18n.t("ui.message_sent"))
  rescue PostingPolicy::Blocked, ActiveRecord::RecordInvalid => error
    @key = SecureRandom.hex(16)
    flash.now[:alert] = error.is_a?(PostingPolicy::Blocked) ? error.message : error.record.errors.full_messages.to_sentence
    render :new, status: :unprocessable_content
  end
end
