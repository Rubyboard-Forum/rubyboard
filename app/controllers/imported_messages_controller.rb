class ImportedMessagesController < ApplicationController
  before_action :require_member
  before_action :prevent_storage
  before_action :load_folder

  def index
    @labels = ImportedMailFolder.visible_to(current_member).sort_by { |label| [label.name.downcase, label.id] }
    @label = selected_label
    scope = if @label
      @label.letters_for(current_member, folder: @folder)
    else
      ImportedMessage.mailbox(current_member, folder: @folder)
    end
    set_pagination(scope.count, per_page: 20)
    @letters = scope.recent.select(:id, :sender_id, :sent_copy, :subject, :created_at)
      .preload(:sender).offset(@offset).limit(20)
    @unread_ids = ImportedMessage.mailbox(current_member, folder: "unread").where(id: @letters.map(&:id)).ids.to_set
    @ignored = ConversationIgnore.peers_for(current_member).pluck(:peer_id).to_set
    if %w[sent all].include?(@folder)
      sent = @letters.select { |letter| letter.sent_by?(current_member) }
      if @label
        filed = @label.filings.where(sent: true).where(imported_message_id: sent.map(&:id)).pluck(:imported_message_id)
        sent.select! { |letter| filed.include?(letter.id) }
      end
      @sent_to = sent_headers(sent.map(&:id))
    end
  end

  def show
    if params[:label].present?
      raise ActiveRecord::RecordNotFound unless /\A[1-9][0-9]{0,18}\z/.match?(params[:label].to_s)
      @label = ImportedMailFolder.visible_to(current_member).find(params[:label])
    end
    # Opening an unread letter changes its state. Keep the detail URL
    # usable on refresh after that first opening.
    @sent_only = @folder == "sent" || (@folder == "all" && params[:copy] == "sent")
    detail_folder = @sent_only ? "sent" : (@folder == "unread" ? "received" : @folder)
    scope = @label ? @label.letters_for(current_member, folder: detail_folder) : ImportedMessage.mailbox(current_member, folder: detail_folder)
    @letter = scope.find(params[:id])
    @return_filters = Pagination.return_pages(params, :page)
    @return_filters[:folder] = @folder unless @folder == "all"
    @return_filters[:label] = @label.id if @label
    @sent = @letter.sent_by?(current_member) && !%w[inbox received unread].include?(@folder)
    @ignored = !@sent && ConversationIgnore.peers_for(current_member).exists?(peer_id: @letter.sender_id)
    return if @ignored && params[:show_once] != "1"

    unless @sent_only
      @delivery = ImportedRecipient.received_by(current_member).find_by(imported_message_id: @letter.id)
    end
    raise ActiveRecord::RecordNotFound unless @sent || @delivery
    @mail_thread_root = MailThreadLink.roots_for([@letter], member: current_member)[@letter]
    if @letter.sender_id == current_member.id && !@sent && @delivery
      @addresses = if @delivery.via_group?
        [{ via_group: true }]
      else
        [{ id: current_member.id, name: current_member.name, blind: @delivery.blind? }]
      end
      @groups = []
    else
      @addresses = @letter.addresses_for(current_member)
      @groups = @letter.group_addresses_for(current_member)
    end
    @folders = @letter.labels_for(current_member)
    @mail_files = @letter.mail_files.released.metadata.order(:id).filter_map do |file|
      file.slice(:id, :name, :comment, :byte_size)
    rescue ActiveRecord::Encryption::Errors::Base
      # A damaged attachment label should not hide the rest of the letter.
      @file_unavailable = true
      nil
    end
    @can_reply = !@sent && @letter.sender_id != current_member.id && @letter.sender.accepts_private_messages? &&
      !board_config.read_only? && !first_post_review_required? && !MessageBlock.between?(current_member, @letter.sender)
    # Check that the actual body can be read before recording its first opening.
    @letter.body
    @delivery&.mark_opened!(current_member) if reader_visit?
  end

  private

  def load_folder
    @folder = params.fetch(:folder, "all")
    raise ActiveRecord::RecordNotFound unless %w[all inbox sent received unread].include?(@folder)
  end

  def selected_label
    return if params[:label].blank?
    @labels.find { |label| label.id.to_s == params[:label] } || raise(ActiveRecord::RecordNotFound)
  end

  # Aggregate only the explicit header, not the number of people a group
  # reached. A group can still be addressed after all deliveries are gone.
  def sent_headers(ids)
    return {} if ids.empty?
    direct = ImportedRecipient.where(imported_message_id: ids, via_group: false)
      .group(:imported_message_id).pluck(:imported_message_id, Arel.sql("MIN(id)"), Arel.sql("COUNT(*)"))
    names = ImportedRecipient.where(id: direct.map(&:second)).joins(:member).pluck(:id, "members.name").to_h
    grouped = ImportedMailGroup.where(imported_message_id: ids)
      .group(:imported_message_id).pluck(:imported_message_id, Arel.sql("MIN(id)"), Arel.sql("COUNT(*)"))
    groups = ImportedMailGroup.where(id: grouped.map(&:second)).pluck(:id, :name).to_h
    headers = direct.to_h { |letter, first, count| [letter, [names.fetch(first), count]] }
    grouped.each do |letter, first, count|
      header = headers[letter] ||= [t("imported_mail.group", name: groups.fetch(first)), 0]
      header[1] += count
    end
    ids.index_with do |id|
      name, count = headers[id]
      if !name
        t("imported_mail.unknown_recipient")
      else
        count == 1 ? name : "#{name} +#{count - 1}"
      end
    end
  end

  def prevent_storage
    response.headers["Cache-Control"] = "private, no-store"
  end
end
