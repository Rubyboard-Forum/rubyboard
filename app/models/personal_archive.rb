require "tempfile"
require "zip"

# Only explicit fields cross this boundary. In particular, never dump a whole
# model, a session, a private moderation record or a draft's submission key.
class PersonalArchive
  class SignedOut < StandardError; end

  def initialize(member)
    @member = member
  end

  # No persistent links, queues or user-named files. The process owns the
  # only open handles. The OS reclaims the file even if a download is cut off.
  def build(login: nil, previous_text: false)
    @previous_text = previous_text && login.present?
    file = Tempfile.create(["rubyboard", ".zip"], binmode: true)
    File.unlink(file.path)
    ApplicationRecord.uncached do
      ForumAccess.with_request_cache do
        ExportSnapshot.read do
          previous_digest = @member.password_digest
          @member = Member.find(@member.id)
          raise SignedOut if @member.closed?
          if login && !(@member.login_allowed? && @member.password_digest == previous_digest &&
                         @member.sessions.active.exists?(login.id))
            raise SignedOut
          end
          @posts = Post.visible_to(@member).where(member: @member)
          @topics = Topic.visible_to(@member).select(:id)
          @forums = Forum.visible_to(@member).select(:id)
          @forum_bans = ForumBan.active.where(member: @member, forum_id: @forums)
          @photos = PostImage.where(member: @member, post_id: @posts.select(:id))
          @attachments = PostAttachment.released.where(post_id: @posts.select(:id))
          # Use one cutoff so mail and its files cannot expire halfway through the export.
          @retention_cutoff = Time.current
          @drafts = Draft.visible_to(@member, at: @retention_cutoff)
          @draft_photos = DraftPhoto.visible_to(@member, at: @retention_cutoff)
          @draft_files = DraftFile.released.where(draft_id: @drafts.originals.select(:id))
          @mail = ImportedMessage.retained_by(@member, at: @retention_cutoff)
          @mail_files = ImportedMailFile.released.where(imported_message_id: @mail.select(:id))
          write_archive(file)
        end
      end
    end
    file.rewind
    file
  rescue StandardError
    file&.close
    raise
  end

  private

  def write_archive(file)
    @zip = Zip::OutputStream.new(file, stream: true)
    @counts = {}
    @reader = ReadingCopy.new(locale: @member.locale, board: BoardSetting.current.name, name: @member.name)
    archived_signature = write_profile
    write_media

    @zip.put_next_entry("data.jsonl")
    records("imported_profile", ImportedProfileValue.personal_for(@member), :engine, :field, :label, :value)
    write_contributions
    write_correspondence
    reading
    report_receipts
    write_guide(archived_signature)
    @zip.put_next_entry("My writing.txt")
    @writing.rewind
    IO.copy_stream(@writing, @zip)
    @reader.write_to(@zip)
  ensure
    @reader&.close
    @writing&.close
    @zip&.close
  end

  def write_profile
    profile = @member.slice(:id, :name, :email, :created_at, :signature,
      :avatar, :time_zone, :locale, :theme, :show_online, :receive_private_messages, :role, :verified_at, :email_less_status,
      *ReadingPreferences::MEDIA_FIELDS)
    details = ProfileValue.download(@member)
    profile["profile_fields"] = details if details.any?
    profile["rank"] = @member.rank.name if @member.rank
    pending = ImportedRankHolder.find_by(member: @member)&.imported_rank
    profile["imported_title"] = pending.label if pending
    profile["board_alerts"] = @member.alert_choices
    profile["alert_mail_frequency"] = alert_mail_frequency
    identity = ArchiveIdentity.find_by(member: @member)
    archived_signature = identity&.archived_signature_for(@member)
    profile["archived_signature"] = archived_signature if archived_signature
    display_settings = identity&.display_settings
    profile["imported_display"] = JSON.parse(display_settings) if display_settings
    earlier = EarlierVisibility.for_member(@member)
    profile["earlier_visibility"] = earlier.download if earlier
    if (pad = MemberNote.pad_for(@member).first)
      entry("notepad.txt", pad.body)
      profile["notepad"] = "notepad.txt"
    end
    entry("profile.json", JSON.pretty_generate(profile))
    archived_signature
  end

  def write_media
    avatar, animation = Avatar.where(member: @member).pick(:jpeg_data, :animation_data)
    entry("avatar.jpg", avatar) if avatar
    entry("avatar.webp", animation) if animation
    @photos.find_each(batch_size: 4) { |photo| entry("photos/#{photo.id}.jpg", photo.jpeg) }
    @draft_photos.find_each(batch_size: 1) { |photo| entry("draft-photos/#{photo.id}.jpg", photo.jpeg) }
    private_photos = @draft_photos.metadata.order(:id).to_a
    @by_draft = private_photos.group_by(&:draft_id)
    @by_submission = private_photos.group_by(&:post_review_id)
    @failed_files = write_files(@attachments, "files", invalid: BoardMove::Invalid)
    @failed_mail_files = write_files(@mail_files, "private-files", invalid: ImportedPrivateFile::Invalid)
    @failed_draft_files = write_files(@draft_files, "draft-files", invalid: ImportedPrivateFile::Invalid)
  end

  def write_guide(archived_signature)
    guide = wording(:instructions, member: @member.name, board: BoardSetting.current.name,
      downloaded: Time.current.utc.iso8601, previous: wording(@previous_text ? :previous : :no_previous))
    notes = [file_warning("files", @failed_files), file_warning("private-files", @failed_mail_files),
      file_warning("draft-files", @failed_draft_files)].compact
    notes << I18n.t!("archived_signature.download", locale: @member.locale) if archived_signature
    counts = @counts.map { |name, count| "#{name} = #{count}" }
    entry("Start here.txt", [guide, *notes, *counts].join("\n") << "\n")
  end

  def write_files(files, directory, invalid:)
    failed = Set.new
    files.find_each(batch_size: 1) do |file|
      entry("#{directory}/#{file.id}.bin", file.verified_bytes)
    rescue invalid
      failed << file.id
    end
    failed
  end

  # Operator-assisted exports run outside the member's web session.
  # Localize human-readable text only, leaving machine records untouched.
  def wording(key, **values)
    I18n.t!("personal_archive.zip.#{key}", locale: @member.locale, **values)
  end

  def file_warning(directory, ids)
    return if ids.empty?
    wording(:file_warning) + "\n" +
      ids.map { |id| "#{directory}/#{id}.bin" }.join("\n")
  end

  def entry(name, content)
    @zip.put_next_entry(name)
    @zip.write(content)
  end

  def records(kind, scope, *fields, batch_size: 100, prepare: nil)
    @counts[kind] = 0
    scope.find_in_batches(batch_size: batch_size) do |batch|
      context = prepare&.call(batch)
      batch.each do |item|
        row = item.slice(*fields)
        row.transform_values! { |value| value.respond_to?(:utc) ? value.utc.iso8601(6) : value }
        row.merge!(yield(item, context)) if block_given?
        @zip.write(JSON.generate(row.merge("type" => kind)) << "\n")
        @counts[kind] += 1
      end
    end
  end

  def text(group, time, title, body, photos: [])
    @reader.add(group, time, title, body, photos: photos)
    @writing.puts("#{time.utc.iso8601}   #{title}\n#{body}\n\n")
  end

  def earlier_versions
    records("previous_text", PostRevision.where(post_id: @posts.select(:id)), :post_id, :body, :markup) do |revision|
      text(:earlier, revision.created_at, "#{wording(:earlier)} · #{wording(:post, id: revision.post_id)}", revision.body)
      { "edited_at" => revision.created_at.utc.iso8601(6), "imported" => false }
    end
    records("imported_previous_text", ImportedHistory.author_versions(@member), :post_id) do |revision|
      fields = revision.fields.slice("body", "markup")
      text(:earlier, revision.occurred_at, "#{wording(:imported)} · #{wording(:post, id: revision.post_id)}", fields.fetch("body"))
      fields.merge("edited_at" => revision.occurred_at.utc.iso8601(6), "imported" => true)
    end
  end

  def post_context(posts)
    [Post.reply_links_for(posts), @photos.for_page(posts)]
  end

  def write_contributions
    @writing = Tempfile.create("rubyboard-writing", binmode: true)
    File.unlink(@writing.path)
    @writing.puts(wording(:writing, board: BoardSetting.current.name), "")
    write_posts
    thanks = PostThank.where(member: @member, post_id: Post.visible_to(@member).select(:id))
    records("post_like", thanks, :post_id, :created_at)
    write_post_history
    write_contribution_media
    write_drafts
    write_submissions
    write_polls
  end

  def write_posts
    records("post", @posts.preload(topic: :forum), :id, :topic_id, :created_at, :updated_at, :body, :markup, :last_edited_at,
      :counted, :show_signature, :edit_locked, :smileys_enabled, :auto_links_enabled, prepare: method(:post_context)) do |post, (links, photos)|
      topic = post.topic
      forum = topic.forum
      subject = post[:subject]
      heading = [topic.title, subject.presence, wording(:post, id: post.id)].compact.uniq.join(" · ")
      text(:posts, post.created_at, "#{forum.name} · #{heading}", post.body, photos: photos.fetch(post.id, []))
      { "forum_id" => forum.id, "forum" => forum.name, "title" => topic.title, "subject" => subject,
        "reply_to_id" => links[post.id]&.id }.compact
    end
  end

  def write_post_history
    edits = PostEditArchive.new(@posts)
    records("post_revision", edits.revisions, *PostEditArchive::REVISION_FIELDS) do |revision|
      { "editor_name" => edits.editor_name(revision.editor) }
    end
    records("historical_edit", edits.historical_edits, *PostEditArchive::HISTORICAL_FIELDS) do |edit|
      { "editor_name" => edits.editor_name(edit.editor) }
    end
    earlier_versions if @previous_text
  end

  def write_contribution_media
    records("photo", @photos.select(:id, :post_id, :alt_text), :id, :post_id, :alt_text)
    records("draft_photo", @draft_photos.metadata, :id, :draft_id, :post_review_id, :alt_text, :byte_size)
    records("attachment", @attachments.metadata, :id, :post_id, :name, :byte_size, :sha256) do |file|
      { "included" => !@failed_files.include?(file.id) }
    end
    records("draft_file", @draft_files.metadata, :id, :draft_id, :byte_size, :created_at, batch_size: 10) do |file|
      file.slice(:name, :sha256).merge("included" => !@failed_draft_files.include?(file.id))
    rescue ActiveRecord::Encryption::Errors::Base
      { "included" => false }
    end
  end

  def write_submissions
    records("submission_receipt", PostReview.status_for(@member).preload(:forum), :id, :created_at) do |review|
      row = { "status" => review.decision || "pending" }
      if ForumAccess.for(@member).allowed?(review.forum_id, :read)
        row["forum_id"] = review.forum_id
        row["forum"] = review.forum.name
        row["reason"] = review.reason if review.decision? && review.reason.present?
        row["post_id"] = review.post_id if review.post_id && @posts.exists?(review.post_id)
      end
      row
    end
    records("pending", PostReview.mine(@member).pending.preload(:forum), :id, :created_at) do |review|
      fields = review.fields
      heading = [wording(:pending, id: review.id), review.forum.name, fields[:title].presence].compact.join(" · ")
      body = [fields[:body]]
      if fields[:poll_question].present?
        body << "#{wording(:poll)}: #{fields[:poll_question]}" << fields[:poll_options]
        body << "#{wording(:poll_days)}: #{fields[:poll_days]}" if fields[:poll_days].present?
      end
      text(:pending, review.created_at, heading, body.join("\n"), photos: @by_submission.fetch(review.id, []))
      { "submission" => fields }
    end
  end

  def write_polls
    polls = Poll.where(topic_id: @topics)
    records("poll", polls.where(member: @member), :id, :topic_id, :question, :options, :created_at, :days, :closed_at) do |poll|
      { "deadline" => poll.deadline&.utc&.iso8601(6), "historical" => poll.historical? }
    end
    votes("vote", PollVote.where(member: @member, poll_id: polls.select(:id)), :created_at)
    votes("historical_vote", HistoricalPollVote.where(member: @member, poll_id: polls.select(:id)))
  end

  def write_drafts
    # Draft.visible_to has already excluded missing and unreadable destinations.
    # A reply points to a topic, so fetch its forum with the rest of the batch.
    prepare = lambda do |batch|
      topics = batch.map(&:destination).grep(Topic)
      Forum.where(id: topics.map(&:forum_id)).pluck(:id, :name).to_h
    end
    records("draft", @drafts.preload(:destination), :id, :subject, :body, :markup, :destination_id, :destination_type,
      :poll_question, :poll_options, :poll_days, :updated_at, :imported, :expires_at, batch_size: 15, prepare: prepare) do |draft, names|
      target = draft.destination
      topic = target if target.is_a?(Topic)
      forum_id = topic ? topic.forum_id : target.id
      forum = topic ? names.fetch(forum_id) : target.name
      heading = [wording(:draft), forum, topic&.title, draft.subject.presence].compact.join(" · ")
      text(:drafts, draft.updated_at, heading, draft.body, photos: @by_draft.fetch(draft.id, []))
      details = { "destination_name" => topic ? topic.title : forum, "forum_id" => forum_id, "forum" => forum }
      details["smf_presentation"] = draft.smf_presentation if draft.smf_presentation
      if !topic && (prefix_id = draft.reply_context&.fetch("topic_prefix_id", nil))
        details["prefix"] = target.topic_prefixes.where(id: prefix_id).pick(:name)
      end
      if topic && draft.reply_context
        parent = draft.reply_context["reply_to_id"]
        quotes = draft.reply_context.fetch("quote_ids", []).map(&:to_i)
        visible = topic.posts.where(id: [parent, *quotes].compact).pluck(:id)
        details["reply_to_id"] = parent if visible.include?(parent)
        details["quote_ids"] = quotes & visible if quotes.any?
      end
      details
    end
  end

  def votes(kind, scope, *fields)
    # Historical labels can be large. Load a small batch and copy only the
    # selected option for polls written by someone else.
    records(kind, scope.preload(:poll), :poll_id, :choice, *fields, batch_size: 10) do |vote|
      poll = vote.poll
      { "topic_id" => poll.topic_id, "question" => poll.question, "choice_label" => poll.options.fetch(vote.choice - 1) }
    end
  end

  def write_imported_mail
    records("inbox_record", ImportedInboxRecord.owned_by(@member).preload(:peer),
      :engine, :kind, :catalog, :origin_id, :fields, batch_size: 12) do |entry|
      entry.request? ? { "sent_to" => entry.peer.name, "peer_id" => entry.peer_id } : {}
    end
    records("mail_folder", ImportedMailFolder.where(member: @member, declared: true), :name)
    records("mail_draft", ImportedMailDraft.owned_by(@member, at: @retention_cutoff),
      :id, :subject, :body, :created_at, :expires_at, batch_size: 10) do |draft|
      text(:unsent, draft.created_at, "#{wording(:unsent)} · #{draft.subject}", draft.body)
      draft.named_recipients.merge(draft.transfer(at: @retention_cutoff).slice("reply_type", "reply"))
    end
    records("mail_file", @mail_files.metadata, :id, :imported_message_id, :byte_size, :created_at, batch_size: 10) do |file|
      file.slice(:name, :comment, :sha256).merge("included" => !@failed_mail_files.include?(file.id))
    rescue ActiveRecord::Encryption::Errors::Base
      { "included" => false }
    end
    write_imported_messages
  end

  def write_imported_messages
    prepare = lambda do |batch|
      copies = ImportedMessage::Copies.new(@member, batch)
      [copies, MailThreadLink.roots_for(batch, member: @member, at: @retention_cutoff)]
    end
    records("imported_mail", @mail.preload(:sender), :id, :subject, :body, :created_at, :expires_at,
      batch_size: 10, prepare: prepare) do |message, (copies, roots)|
      addresses = copies.addresses(message)
      delivery = copies.delivery(message)
      row = { "from" => message.sender.name, "from_id" => message.sender_id,
        "addresses" => addresses, "sent" => message.sent_by?(@member) }
      row["thread_root"] = thread_root_metadata(roots[message]) if roots[message]
      groups = copies.groups(message)
      labels = copies.labels(message, at: @retention_cutoff)
      row["groups"] = groups if groups.any?
      row["sent_labels"] = labels[:sent] if labels[:sent].any?
      if (state = message.sent_state_for(@member, at: @retention_cutoff))
        row["sent_state"] = state
      end
      if delivery
        row["read"] = delivery.opened?
        row["read_at"] = delivery.opened_at.utc.iso8601(6) if delivery.opened? && delivery.opened_at
        row.merge!(delivery.transfer(labels[:received]).slice(*BoardMove::MailItem::COPY_METADATA))
      end
      text(:imported, message.created_at, imported_mail_heading(message, addresses, groups), message.body)
      row
    end
  end

  def imported_mail_heading(message, addresses, groups)
    names = addresses.map do |address|
      next wording(:via_group, name: address[:name]) if address[:via_group]
      address[:blind] ? wording(:bcc, name: address[:name]) : address[:name]
    end
    groups.each do |group|
      name = wording(:group, name: group[:name])
      names << (group[:blind] ? wording(:bcc, name: name) : name)
    end
    heading = wording(:address, sender: message.sender.name, recipient: names.join(", "))
    heading += " · #{message.subject}" if message.subject.present?
    heading
  end

  def thread_root_metadata(root)
    { "type" => (root.is_a?(PrivateMessage) ? "message" : "imported_mail"), "id" => root.id }
  end

  def write_messages
    messages = PrivateMessage.retained_by(@member, at: @retention_cutoff)
    prepare = ->(batch) { MailThreadLink.roots_for(batch, member: @member, at: @retention_cutoff) }
    records("message", messages.preload(:sender, :recipient), :id, :body, :created_at, prepare: prepare) do |message, roots|
      heading = wording(:address, sender: message.sender.name, recipient: message.recipient.name)
      row = { "from" => message.sender.name, "to" => message.recipient.name,
        "from_id" => message.sender_id, "to_id" => message.recipient_id }
      row["thread_root"] = thread_root_metadata(roots[message]) if roots[message]
      if message.recipient_id == @member.id
        row["read"] = message.read_at.present?
        row["read_at"] = message.read_at&.utc&.iso8601(6) unless message.read_time_unknown?
      end
      row["imported_until"] = message.imported_until.utc.iso8601(6) if message.imported_until
      if message.has_subject?
        heading += " · #{message.subject}"
        row["subject"] = message.subject
      end
      text(:messages, message.created_at, heading, message.body)
      row
    end
  end

  def write_correspondence
    write_messages
    write_imported_mail
    chat = ChatLine.where(member: @member, created_at: 24.hours.ago.., board_extension: BoardExtension.enabled)
    records("chat", chat, :body, :created_at) do |line|
      text(:chat, line.created_at, wording(:chat), line.body)
      {}
    end
    records("contact", MemberContact.where(member: @member).preload(:peer), :peer_id, :created_at) do |contact|
      { "name" => contact.peer.name }
    end
    preference("block", MessageBlock, :blocked_id)
    preference("conversation_archive", ConversationArchive, :peer_id)
    preference("conversation_ignore", ConversationIgnore, :peer_id)
    preference("ignored_member", MemberIgnore, :ignored_id)
  end

  # Preferences outlive the correspondence. Use current public attribution
  # rather than looking up an expired message or an original import name.
  def preference(kind, model, key)
    names = ->(batch) { Member.attributed.where(id: batch.map { |record| record[key] }).pluck(:id, :name).to_h }
    records(kind, model.where(member: @member), key, :created_at, prepare: names) do |record, people|
      { "name" => people[record[key]] }.compact
    end
  end

  def reading
    # Match the forum's posting notice. Owners bypass local posting bans.
    access = ForumAccess.for(@member)
    if access.signed_in? && !access.owner?
      records("forum_ban", @forum_bans.preload(:forum), :forum_id, :expires_at) do |ban|
        { "name" => ban.forum.name }
      end
    end
    records("saved_post", SavedPost.available_to(@member).preload(post: :topic), :post_id, :created_at) do |entry|
      { "topic_id" => entry.post.topic_id, "title" => entry.post.topic.title }
    end
    records("follow", TopicFollow.where(member: @member, topic_id: @topics).preload(:topic),
      :topic_id, :kind, :created_at) { |follow| { "title" => follow.topic.title } }
    records("mute", ForumMute.where(member: @member, forum_id: @forums).preload(:forum),
      :forum_id) { |mute| { "name" => mute.forum.name } }
    records("forum_watch", ForumWatch.where(member: @member, forum_id: @forums).preload(:forum),
      :forum_id, :created_at) { |watch| { "name" => watch.forum.name } }
    records("read", ReadMark.where(member: @member, topic_id: @topics).preload(:topic),
      :topic_id, :post_id) { |mark| { "title" => mark.topic.title } }
    records("search", SavedSearch.available_to(@member).preload(:forum), :name) do |search|
      { "filters" => search.filters, "forum" => search.forum&.name }.compact
    end
    alerts = Alert.visible_to(@member).joins(post: :topic).select("alerts.*, posts.topic_id, topics.title")
    records("alert", alerts, :post_id, :reason, :created_at, :read_at, :topic_id, :title)
    records("earlier_alert", EarlierAlert.for_member(@member), :occurred_at, :engine, batch_size: 16) do |record|
      earlier = EarlierAlert.from(record)
      { "category" => earlier.category, "read" => earlier.read }
    end
  end

  def alert_mail_frequency
    return "off" unless @member.verified? && @member.email.present?

    preference = AlertMail.for(@member)
    return "off" if !preference || preference.bounced_at? || !AlertMail::OPTIONS.value?(preference.frequency)

    preference.frequency
  end

  def report_receipts
    # Match the member's own activity page, even if they also have access to
    # the moderator queue. Report subjects and staff see different fields.
    prepare = lambda do |batch|
      Post.visible_to(@member).joins(:topic).where(id: batch.map(&:post_id)).pluck(:id, "topics.forum_id").to_h
    end
    records("report_receipt", Report.reported_by(@member).preload(:forum), :id, :category, :details, :created_at,
      prepare: prepare) do |report, live|
      row = report_location(report, live).merge("status" => report.resolved_at? ? "closed" : "awaiting_review")
      if report.reason_label
        row["reason_label"] = report.reason_label
        row["reason_requires_details"] = report.reason_requires_details
      end
      row
    end
    records("warning", Report.warnings_for(@member).preload(:forum, :resolution, :appeal), :id, :updated_at, :warning_read_at,
      prepare: prepare) do |report, live|
      row = report_location(report, live).merge("reason" => report.resolution.reason)
      if (appeal = report.appeal)
        row["appeal"] = { "statement" => appeal.statement, "created_at" => appeal.created_at.utc.iso8601(6),
          "status" => appeal.pending? ? "pending" : appeal.outcome }
        row["appeal"]["review_reason"] = appeal.review_reason unless appeal.pending?
      end
      row
    end

    # Same retention rule as My message reports, with the ZIP's fixed cutoff.
    messages = MessageReport.where(reporter: @member).where("created_at > ?", @retention_cutoff.utc - MessageReport::RETENTION)
    records("message_report_receipt", messages.preload(:author), :id, :category, :created_at) do |report|
      row = { "author" => report.author.name, "expires_at" => report.expires_at.iso8601(6),
        "status" => report.resolved_at? ? "closed" : "awaiting_review" }
      row["outcome"] = report.outcome if report.resolved_at?
      row
    end
  end

  def report_location(report, live_posts)
    row = { "forum_id" => report.forum_id, "forum" => report.forum.name }
    row["post_id"] = report.post_id if live_posts[report.post_id] == report.forum_id
    row
  end
end
