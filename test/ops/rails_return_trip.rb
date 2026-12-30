# Feed a native reread of the synthetic test/ops/forum_move.rb board
# through RubyBoard itself. Use a fresh, empty Rails test database.
abort "Use an empty disposable test database." unless Rails.env.test? && ENV["DISPOSABLE_TEST"] == "yes" &&
  Member.none? && Forum.none? && Category.none?
require_relative "account_fields_fixture"
require_relative "post_control_fixture"
require_relative "post_render_fixture"
require_relative "forum_rule_fixture"
require_relative "help_fixture"
require_relative "calendar_fixture"
require_relative "activity_fixture"
require_relative "reason_fixture"
require_relative "notice_fixture"
require_relative "smiley_fixture"
require_relative "inbox_record_fixture"
source = Pathname.new(ARGV.fetch(0)).realpath
target = Pathname.new(ARGV.fetch(1))
target.mkdir(0o700)

archives = ["PK\x05\x06".b + "\0".b * 18, "GIF89a".b + "\x01\0\x01\0\x80\0\0\xff\xff\xff\0\0\0;".b, "\xff\xd8\xffnot-an-image".b]
if BoardMove.preserve_post_files?
  archives.concat(["Held bytes".b, "<script>fixture()</script>".b, "\x7fELFfixture".b])
end
counts = { "forum" => 2, "topic" => 2, "post" => 4, "poll" => 1, "poll_ballot" => 2, "edit" => 1,
  "message" => 3, "mail_item" => 4, "attachment" => archives.size, "image" => 2, "avatar" => 2 }
counts["profile"] = 1 if ENV["CHECK_PROFILE_FIELDS"] == "yes"
extra = ENV["CHECK_FOLDERS"] == "yes" ? 1 : 0
BoardMove::ENGINES.each do |engine|
  ApplicationRecord.transaction do
    path = source.join(engine)
    out = target.join(engine).tap { |dir| dir.mkdir(0o700) }
    make = -> { BoardMove::Import.new(path, source: engine, message_history: "retained") }
    trial = make.call
    trial.run
    raise "Rehearsal left private records" if Member.exists? || ImportedHistory.exists? || ImportedProfileValue.exists? || ImportedMessage.exists? || ImportedRecipient.exists? || PostAttachment.exists? || MoveReceipt.exists?
    raise "Rehearsal left image originals" if ImportedImageOriginal.exists?
    raise "Rehearsal left headers" if ImportedMailGroup.exists? || ImportedMailFolder.exists? || ImportedMailFiling.exists?
    raise "Rehearsal left site settings" if ImportedSiteSetting.exists?
    raise "Rehearsal left imported calendars" if ImportedCalendarRecord.exists?
    raise "Rehearsal left inbox copies" if ImportedInboxRecord.exists?
    raise "Rehearsal left smiley definitions" if ImportedSmileyRecord.exists?
    raise "Rehearsal left contact notices" if ImportedNoticeRecord.exists?
    raise "Rehearsal left imported reasons" if ImportedReasonRecord.exists? || ReportReason.exists?
    raise "Rehearsal left imported activity" if ImportedActivityRecord.exists?
    raise "Rehearsal left imported help" if ImportedHelpRecord.exists?
    raise "Rehearsal left forum rules" if ForumRule.exists?
    make.call.run(apply: trial.approval)
    receipt = MoveReceipt.find_by!(source: engine)
    raise "Receipt changed after trial" unless receipt.outcomes == trial.outcomes
    if ENV["CHECK_ACCOUNT_FIELDS"] == "yes"
      expected_holds = { "Author" => "warning_review", "Host" => "newcomer", "Peer" => "warning_block" }
      AccountFieldsFixture::RECORDS.each do |name, fields|
        owner = Member.find_by!(name: name)
        archive = ArchiveIdentity.find_by!(member: owner)
        raise "Account fields changed" unless archive.account_fields == fields
        raise "Incorrect standing" unless archive.standing_hold == expected_holds[name] &&
          archive.claim_holds.include?(:source_standing) == expected_holds.key?(name)
        choices = BoardMove::AccountFields::DEFAULTS.merge(BoardMove::AccountFields.reading(fields))
        raise "Incorrect reading settings" unless owner.attributes.slice(*choices.keys) == choices
      end
      raise "Standing queue changed" unless ArchiveIdentity.standing_review.count == 3
    end
    if ENV["CHECK_MEMBER_EVIDENCE"] == "yes"
      %w[Author Reader Host Peer].each do |name|
        owner = Member.find_by!(name: name)
        archive = ArchiveIdentity.find_by!(member: owner)
        raise "Contact became usable or went missing" unless owner.email.nil? && !owner.login_allowed? &&
          archive.contact == "#{name.downcase}@example.invalid"
        raise "Public byline changed" unless archive.reference.original_name == name
        raise "Private earlier name lost" unless archive.earlier_name == (name == "Author" ? "Márta López" : nil)
      end
      raise "Unexpected archived contact" unless ArchiveIdentity.where.not(contact: nil).count == 4
    end
    if ENV["CHECK_PRIVATE_SIGNATURE"] == "yes"
      author = Member.find_by!(name: "Author")
      original = ArchiveIdentity.find_by!(member: author)
      raise "Hidden signature lost or shown" unless author.signature == "" &&
        original.archived_signature_for(author) == "[b]Cámara[/b]"
    end
    if ENV["CHECK_POST_LIKES"] == "yes"
      raise "Post thanks changed" unless receipt.retained("post_like") == 3 && PostThank.count == 3 &&
        PostThank.where(created_at: Time.at(0)).sole.member.name == "Host" && !BoardSetting.current.post_thanks_enabled?
    end
    if ENV["CHECK_MAIL_THREADS"] == "yes"
      counts["mail_thread"] = 3
      raise "Conversation links changed" unless receipt.retained("mail_thread") == 3 && MailThreadLink.count == 3
    end
    with_receipts = engine == "mybb18" && ENV["CHECK_MAIL_RECEIPTS"] == "yes"
    counts["message"] = with_receipts ? 1 : 3
    if with_receipts
      originals = ImportedMessage.includes(:recipients).index_by(&:body)
      { "private" => 1, "Long title" => 2 }.each do |body, state|
        copy = originals.fetch(body).recipients.sole
        raise "Changed historical receipt" unless copy.copy_state == { "receipt" => state } && copy.opened? == (state == 2)
        raise "Receipt stored in clear" if copy.copy_state_before_type_cast.include?("receipt")
      end
    end
    if ENV["CHECK_MAIL_DETAILS"] == "yes"
      direct = (with_receipts ? ImportedMessage : PrivateMessage).all.detect { |mail| mail.body == "private" }
      archived = ImportedMessage.all.detect { |mail| mail.subject == "Club 2" }
      raise "Missing private editor evidence" unless direct.source_details.dig("fields", "message_edit_user") == 23
      raise "Private edit details in clear" if direct.source_details_before_type_cast.include?("Corrected")
      display = ImportedMessage.all.detect { |mail| mail.subject == "Club 4" }
      raise "SMF sender origin lost" unless display.source_details.dig("fields", "from_name") == "Earlier display &amp; spelling"
      raise "Missing archived icon" unless archived.source_details.dig("fields", "icon") == 5
    end
    if ENV["CHECK_COPY_STATE"] == "yes"
      letter = ImportedMessage.all.detect { |mail| mail.subject == "Negatives" }
      raise "Sent action missing" unless letter.sent_state.values_at("action", "important") == ["replied", true]
      raise "Reader action missing" unless ImportedRecipient.where(imported_message: letter).sole.copy_state.values_at("action", "important") == ["forwarded", true]
    end
    if ENV["CHECK_POST_CONTROLS"] == "yes"
      stats = receipt.outcomes.fetch("post_control")
      raise "Post controls unreconciled" unless stats.values_at("retained", "locked", "uncounted", "linked", "signature_hidden") == [4, 1, 2, 2, 1]
      ids = [Post.find_by!(body: "Hi"), Post.find_by!(body: "Look at this"), Post.find_by!("body LIKE ?", "Guest post%"), Post.find_by!(body: "")].map(&:id)
      PostControlFixture.rows(*ids).each do |row|
        actual = Post.find(row[:post])
        raise "Changed individual post controls" unless actual.reply_to_id.to_i == row[:reply_to] &&
          actual.attributes.slice(*BoardMove::PostControls::FLAGS) == row.except(:post, :reply_to).transform_keys(&:to_s)
      end
    end
    if ENV["CHECK_POST_RENDER"] == "yes"
      counts["post_render"] = 4
      raise "Missing post renderer choices" unless receipt.retained("post_render") == 4
      samples = [Post.find_by!(body: "Hi"), Post.find_by!(body: "Look at this"), Post.find_by!("body LIKE ?", "Guest post%"), Post.find_by!(body: "")]
      raise "Incorrect post renderer flags" unless samples.map(&:render_source) == PostRenderFixture::SETTINGS &&
        samples.map { |post| [post.smileys_enabled?, post.auto_links_enabled?] } == [[false, false], [true, true], [false, true], [true, true]]
    end
    if ENV["CHECK_POST_FORMATS"] == "yes"
      raise "Unreconciled post formats" unless receipt.retained("post_format") == 4 &&
        Post.find_by!(body: "Look at this").markup == "markdown" && Post.find_by!(body: "Hi").markup == "plain" &&
        Post.find_by!(body: "").markup == "plain" && Post.find_by!("body LIKE ?", "Guest post%").markup == "bbcode"
    end
    raise "Receipt file count" unless receipt.outcomes.values.sum { |row| row.fetch("held") } ==
      PostAttachment.held.count + DraftFile.count + ImportedMailFile.count + ForumArtwork.count + ForumArtworkVariant.count
    if ENV["CHECK_CALENDAR"] == "yes"
      counts["calendar_record"] = CalendarFixture.rows.size
      raise "Calendar receipt changed" unless receipt.retained("calendar_record") == counts["calendar_record"]
      CalendarFixture.check!(ImportedCalendarRecord.where(source: engine).map(&:transfer_row))
    end
    if ENV["CHECK_INBOX_RECORDS"] == "yes"
      counts["inbox_record"] = InboxRecordFixture.rows.size
      raise "Inbox receipt changed" unless receipt.retained("inbox_record") == counts["inbox_record"]
      InboxRecordFixture.check!(ImportedInboxRecord.where(source: engine).map(&:transfer_row), Member.pluck(:id, :name).to_h)
    end
    if ENV["CHECK_SMILEY_CATALOG"] == "yes"
      counts["smiley_record"] = SmileyFixture.rows.size
      raise "Smiley receipt changed" unless receipt.retained("smiley_record") == counts["smiley_record"]
      SmileyFixture.check!(ImportedSmileyRecord.where(source: engine).map(&:transfer_row))
    end
    if ENV["CHECK_NOTICES"] == "yes"
      counts["notice_record"] = NoticeFixture.rows.size
      raise "Contact notice receipt changed" unless receipt.retained("notice_record") == counts["notice_record"]
      NoticeFixture.check!(ImportedNoticeRecord.where(source: engine).map(&:transfer_row))
    end
    if ENV["CHECK_REASONS"] == "yes"
      counts["reason_record"] = ReasonFixture.rows.size
      raise "Reason receipt changed" unless receipt.retained("reason_record") == counts["reason_record"]
      ReasonFixture.check!(ImportedReasonRecord.where(source: engine).map(&:transfer_row))
      raise "Source choices were enabled" if ReportReason.exists?
    end
    if ENV["CHECK_ACTIVITY"] == "yes"
      counts["activity_record"] = ActivityFixture.rows.size
      raise "Activity receipt changed" unless receipt.retained("activity_record") == counts["activity_record"]
      ActivityFixture.check!(ImportedActivityRecord.where(source: engine).map(&:transfer_row))
    end
    if ENV["CHECK_HELP"] == "yes"
      counts["help_record"] = HelpFixture.rows.size
      raise "Help receipt changed" unless receipt.retained("help_record") == counts["help_record"]
      HelpFixture.check!(ImportedHelpRecord.where(source: engine).map(&:transfer_row))
    end
    if ENV["CHECK_FORUM_RULES"] == "yes"
      counts["forum_rule"] = 3
      raise "Rule receipt changed" unless receipt.retained("forum_rule") == 3
      raise "Forum rules activated without review" if ForumRule.any?(&:public?)
      ForumRuleFixture.check!(engine, ForumRule.all.map(&:transfer_row), Forum.pluck(:id, :name).to_h)
    end
    if ENV["CHECK_RANKS"] == "yes"
      raise "Native ranks went live without approval" if Rank.exists? || Member.where.not(rank_id: nil).exists?
      raise "Missing rank review" unless receipt.retained("rank") == 2 && receipt.retained("rank_holder") == 1
      raise "Wrong rank threshold" unless ImportedRank.find_by!(label: "Photographer").minimum_posts == 125
      holder = ImportedRankHolder.sole
      raise "Wrong title holder" unless holder.member.name == "Reader" && holder.imported_rank.minimum_posts.nil?
    end
    if receipt.retained("artwork").positive?
      raise "Artwork was published on import" if ForumArtwork.published.exists?
      raise "Artwork missing on rehearsal" unless receipt.retained("artwork") == ForumArtwork.count &&
        receipt.retained("artwork_link") == ForumArtworkLink.count && receipt.retained("artwork_variant") == ForumArtworkVariant.count
    end
    raise "Receipt mail count" unless receipt.retained("mail_item") == ImportedMessage.count
    raise "Receipt draft count" unless receipt.retained("draft") == Draft.originals.count
    raise "Unreconciled receipt" unless receipt.outcomes.all? { |kind, row| row["retained"] + row["skipped"] == receipt.packaged.fetch(kind) }
    puts "#{engine} reconciled #{receipt.outcomes.size} imported record types"
    audit = BoardMove::AccessCheck.new(path, source: engine).run
    raise "Access check failed #{audit.inspect}" unless audit[:ok] && audit[:checked][:forums] == 2 &&
      audit[:checked][:accounts] >= 5 && audit[:checked][:records].positive?
    puts "#{engine} checked imported access #{audit.to_json}"
    if ENV["CHECK_HISTORY"] == "yes"
      counts["history"] = ImportedHistory.count + MemberNote.count
      if ENV["CHECK_MEMBER_NOTES"] == "yes" && engine == "mybb18"
        raise "Incorrect note count" unless MemberNote.count == 2 && MemberNote.distinct.count(:member_id) == 1
        MemberNote.find_each do |note|
          raise "Plaintext note" if note.body_before_type_cast.include?(note.body)
          raise "Mismatched note owner" unless MemberNote.pad_for(note.member).exists?
        end
        raise "Incorrect protected counts" unless receipt.retained("history") == counts["history"]
      end
      if ENV["CHECK_ACCESS_SNAPSHOT"] == "yes"
        raise "Access snapshot missing" unless audit[:checked].values_at(:snapshots, :archived_records) == [1, 5]
        raise "Historical grant or ban replayed" if ForumGrant.exists? || ForumBan.exists?
        saved = ImportedHistory.where(kind: "access_snapshot").sole
        raise "Snapshot stored unencrypted" if saved.payload_before_type_cast.include?(saved.fields["payload"])
      end
      records = ImportedHistory.where(engine: "rubyboard").where.not(kind: "access_snapshot")
      raise "History not preserved" unless records.count == 3 && records.where(kind: "revision").sole.fields["body"] == "Private previous version"
      raise "Staff action replayed" if ModerationEvent.exists? || Report.exists? || PostRevision.exists?
      raise "Exposed history" if records.any? { |row| row.payload_before_type_cast.include?("Private ") }
      if ENV["CHECK_HIDDEN_FILES"] == "yes"
        raise "Incorrect archived file usage" unless ImportedHistory.file_bytes == 400_000
        raise "Exposed archived file" if PostAttachment.exists?(name: "Former meeting.txt")
        raise "Exposed file name" if ImportedHistory.where(kind: "hidden_file_head").sole.payload_before_type_cast.include?("Former meeting")
      end
    end
    raise "Unprotected board" if Forum.visible_to(nil).exists? || Member.all.any?(&:login_allowed?)
    raise "Topic structure" unless Forum.where.not(parent_id: nil).count == 1 && Topic.count == 2 && Post.count == 4
    empty = Post.where(body: "").sole
    raise "Missing attachment-only post" unless PostAttachment.where(post: empty).sole.name == "Damaged photo.jpg.bin"
    expected_direct = with_receipts ? ["Retained"] : ["Long title", "Retained", "private"]
    raise "Message retention" unless PrivateMessage.available.map(&:body).sort == expected_direct
    if ENV["CHECK_MAIL_FOLDERS"] == "yes"
      counts["mail_folder"] = 3 + extra + (ENV["CHECK_HISTORY"] == "yes" ? 1 : 0)
      raise "Folder count changed" unless receipt.retained("mail_folder") == counts["mail_folder"] &&
        ImportedMailFolder.where(declared: true).count == counts["mail_folder"]
      raise "Empty folder acquired mail" if ImportedMailFolder.joins(:member).where(members: { name: %w[Reader Peer] }).joins(:filings).exists?
    end
    group_headers = engine.start_with?("phpbb") ? extra : 0
    if ENV["PRESERVE_GROUP_MAIL"] == "yes" && extra.positive?
      group_headers += 1
      archived = ImportedMailGroup.where(group_id: nil).sole
      letter = archived.imported_message
      raise "Wrong protected group" unless archived.blind? && archived.name == (engine.start_with?("phpbb") ? "Former club" : "Film Club")
      raise "Recovered letter or deadline changed" unless letter.sent_copy? && letter.body == "Held message" &&
        letter.expires_at.to_i == letter.created_at.to_i + 7_192 && letter.recipients.sole.member.name == "Reader"
      raise "Unencrypted protected letter" if letter.body_before_type_cast.include?("Held message")
    end
    private_files = ENV["PRESERVE_MAIL_FILES"] == "yes" && ENV["CHECK_MAIL_FILES"] == "yes"
    additional_letter = private_files ? 1 : 0
    additional_letter += 2 if with_receipts
    counts["mail_item"] = 4 + extra + group_headers + additional_letter
    raise "Mailbox retention" unless ImportedMessage.available.count == counts["mail_item"] && ImportedRecipient.retained.count == 5 + extra + group_headers + additional_letter &&
      ImportedRecipient.retained.where(opened: true).count == 2 + extra + (with_receipts ? 1 : 0) && ImportedRecipient.retained.where(blind: true).count == 1 + group_headers
    # phpBB can keep a single ordinary sent folder, but needs protected
    # history to return the sent folder on a group-addressed letter as well.
    expected_filings = 2 * extra
    expected_filings += extra if engine.start_with?("phpbb") && ENV["CHECK_HISTORY"] == "yes"
    raise "Wrong filing count" unless ImportedMailFiling.count == expected_filings
    raise "Mail headers" unless ImportedMailGroup.count == group_headers &&
      ImportedRecipient.where(via_group: true).count == group_headers && ImportedRecipient.where(inbox: false, replied: true).count == extra
    raise "History" unless HistoricalPostEdit.count == 1 && Poll.sole.historical? && HistoricalPollVote.count == 2
    raise "Wrong attachment state" unless PostAttachment.held.count == archives.size && PostAttachment.released.none?
    if ENV["CHECK_POST_DRAFTS"] == "yes"
      archive = BoardMove.preserve_drafts?
      counts["draft"] = engine == "smf20" && !archive ? 0 : 3
      counts["draft_file"] = archive ? 4 : (engine == "mybb18" ? 1 : 0)
      raise "Draft originals" unless Draft.originals.count == counts["draft"] && Draft.working.none?
      raise "Wrong draft file count" unless DraftFile.count == counts["draft_file"] && DraftFile.released.none?
      if engine == "mybb18"
        review = BoardMove::DraftFileReview.new(engine)
        entries = []
        review.each { |record| entries << record }
        safe = Digest::SHA256.hexdigest("Unpublished\x00\xff".b)
        original = entries.find { |entry| entry.fetch(:sha256) == safe }.fetch(:file_id)
        checked = review.review(original, action: "release")
        review.review(original, action: "release", apply: checked.fetch(:approval))
        raise "Lost draft file" unless DraftFile.released.sole.draft.subject == "Darkroom"
      end
    end
    if ENV["CHECK_MAIL_DRAFTS"] == "yes"
      archive = BoardMove.draft_history?(engine) && BoardMove.preserve_drafts?
      counts["mail_draft"] = engine == "smf20" && !archive ? 0 : 1
      raise "Wrong draft count" unless ImportedMailDraft.count == counts["mail_draft"]
      if archive || %w[smf21 mybb18].include?(engine)
        draft = ImportedMailDraft.sole
        raise "Draft reply lost" unless draft.imported_message&.subject == "Club 1" && draft.member.name == "Host"
        raise "Draft audience changed" unless draft.named_recipients.transform_values { |people| people.pluck(:name) } ==
          { "to" => ["Author"], "bcc" => ["Reader"] }
      end
    end
    if ENV["CHECK_MAIL_FILES"] == "yes"
      counts["mail_file"] = private_files ? 7 : (engine.start_with?("phpbb") ? 1 : 0)
      raise "Private file count changed" unless ImportedMailFile.count == counts["mail_file"]
      if counts["mail_file"].positive?
        raise "Unexpected release" if ImportedMailFile.released.exists?
        file = ImportedMailFile.all.find { |item| item.name == "Meeting.txt" }
        if private_files
          raise "Private file with renewed deadline" unless ImportedMessage.joins(:mail_files).distinct.pluck(:expires_at).uniq.size == 1
          raise "Wrong private attachment parents" unless ImportedMailFile.all.to_a.group_by(&:imported_message_id).size == 4
        end
        raise "Wrong file" unless file.verified_bytes == "Private notes\x00\xff".b && file.imported_message.subject == "Club 1"
        review = BoardMove::MailFileReview.new(engine)
        entries = []
        review.each { |record| entries << record }
        original = entries.find { |entry| entry.fetch(:sha256) == file.sha256 }.fetch(:file_id)
        if private_files
          unsafe = entries.find { |entry| entry.fetch(:sha256) == Digest::SHA256.hexdigest("MZunsafe") }
          begin
            review.review(unsafe.fetch(:file_id), action: "release")
            raise "Unsafe private attachment could be released"
          rescue BoardMove::Invalid => error
            raise unless error.message.include?("must stay on hold")
          end
        end
        trial_file = review.review(original, action: "release")
        raise "Wrong readers" unless trial_file[:readers] == 4 && !trial_file[:applied]
        review.review(original, action: "release", apply: trial_file.fetch(:approval))
        raise "File remained held" unless file.reload.released_at
      end
    end
    if ENV["CHECK_CONTACTS"] == "yes"
      raise "Contact count" unless receipt.retained("contact") == 3
      pairs = MemberContact.includes(:member, :peer).map { |row| [row.member.name, row.peer.name, row.created_at.nil?] }
      raise "Wrong contact direction or date" unless pairs.sort == [["Author", "Host", false], ["Host", "Peer", true], ["Host", "Reader", false]]
    end
    if ENV["CHECK_INBOX"] == "yes"
      author, peer = %w[Author Peer].map { |name| Member.find_by!(name: name) }
      raise "Author inbox closed" unless author.receive_private_messages?
      raise "Reader inbox reopened" if Member.find_by!(name: "Reader").receive_private_messages?
      blocked = MessageBlock.exists?(member: author, blocked: peer)
      hidden = MemberIgnore.exists?(member: author, ignored: peer)
      raise "Wrong message block" unless blocked == !engine.start_with?("phpbb")
      raise "Wrong ignored author" unless hidden
      raise "Invented reciprocal block" if MessageBlock.exists?(member: peer, blocked: author)
    end
    if ENV["CHECK_ALERTS"] == "yes"
      author, host = %w[Author Host].map { |name| Member.find_by!(name: name) }
      raise "Author alert settings" unless author.alert_choices == { "mention" => true, "reply" => false, "new_topic" => true }
      raise "Host alert settings" unless host.alert_choices == { "mention" => false, "reply" => true, "new_topic" => false }
      raise "Mail consent inferred" if AlertMail.exists?
      raise "Misassigned watch" unless ForumWatch.sole.member == author && ForumWatch.sole.forum.name == "Pictures"
    end
    if ENV["CHECK_DISPLAY"] == "yes"
      expected = {
        "Author" => ["Madrid", "es-ES", "midnight", "green"],
        "Host" => ["UTC+05:45", "en-GB", "classic", "blue"],
        "Peer" => ["UTC-02:30", "en", "midnight", "fox"],
        "Reader" => ["UTC", "en", "classic", "fox"]
      }
      expected.each do |name, settings|
        member = Member.find_by!(name: name)
        raise "Changed settings for #{name}" unless member.values_at(:time_zone, :locale, :theme, :avatar) == settings
        raise "Reader became visible" if member.show_online?
        archived = ArchiveIdentity.find_by!(member: member)
        raise "Missing private settings" if archived.display_settings.blank? || archived.display_settings_before_type_cast.include?("midnight")
      end
      counts["display"] = receipt.retained("display")
      raise "Settings count" unless counts["display"] >= expected.size
    end
    if ENV["CHECK_PRIVATE_PREFERENCES"] == "yes"
      counts.merge!("saved_search" => 2, "profile_archive" => 1)
      profile = ImportedProfileValue.where(archived: true).sole
      raise "Stored profile reference" if profile.personal? || profile.value_before_type_cast.include?("Former club")
      raise "Missing former profile field" unless profile.member.name == "Host" && profile.value == "Former club 2789"
      search = SavedSearch.all.detect { |row| row.name == "Club negatives" }
      raise "Saved query changed" unless search.member.name == "Host" && search.forum.name == "Pictures" &&
        search.filters.except(:forum_id) == { q: "Darkroom prints", author: "Author" }
      raise "Search exposed" if search.criteria_before_type_cast.include?("Darkroom") || search.name_before_type_cast.include?("negatives")
      raise "Unclaimed preferences exposed" if SavedSearch.available_to(search.member).exists?
      raise "Bookmark became a subscription" unless TopicFollow.where(kind: "bookmark").sole.member.name == "Author"
      raise "Wrong mute" unless ForumMute.sole.member.name == "Peer" && ForumMute.sole.forum.name == "Pictures"
      [ConversationArchive.sole, ConversationIgnore.sole].each do |choice|
        raise "Wrong private peer" unless choice.member.name == "Host" && choice.peer.name == "Peer"
      end
    end
    if ENV["CHECK_READ_MARKS"] == "yes"
      mark = ReadMark.sole
      raise "Read state lost" unless mark.member.name == "Host" && mark.topic.title == "Café"
      raise "Read marker advanced" unless mark.topic.first_unread(mark.member).body.start_with?("Guest post")
    end
    if ENV["CHECK_OLD_LINKS"] == "yes"
      raise "Announcement scope lost" unless Topic.where(board_pin: true).sole.title == "Café"
      raise "Wrong old address count" unless LegacyAlias.where(batch: engine, source: "camera").count == 3
      raise "Wrong old topic link" unless LegacyAlias.find_by!(kind: "topic").local_id == Topic.find_by!(title: "Café").id
      counts.merge!("board_pin" => 1, "topic_alias" => 3, "post_alias" => 5, "forum_alias" => 3)
    end
    if ENV["CHECK_SITE_SETTINGS"] == "yes"
      counts["site_settings"] = 1
      saved = ImportedSiteSetting.sole
      raise "Missing board settings" unless saved.source == engine && receipt.retained("site_settings") == 1
      raise "Original stored in plain text" if saved.fields_before_type_cast.include?("Darkroom")
      raise "Live board settings changed" if BoardSetting.exists?
      current = BoardSetting.current
      saved.apply!(keys: %w[name topics_per_page], revision: current.revision)
      adopted = BoardSetting.current
      raise "Owner changes missing" unless adopted.name == "Darkroom & Café" && adopted.topics_per_page == 34
      raise "Unselected fields changed" unless adopted.tagline == current.tagline && adopted.time_zone == current.time_zone
    end
    quote = ""
    if ENV["CHECK_QUOTES"] == "yes"
      counts["quote_ref"] = 1
      quote = "\n山 [quote=Author]Look at this[/quote]"
      link = PostCitation.sole
      raise "Quote linked to wrong post" unless link.post.body.start_with?("Guest post") && link.quoted_post.body == "Look at this"
      raise "Quote not reconciled" unless receipt.retained("quote_ref") == 1
      raise "Quote offset changed" unless PostMarkup.quote_offsets(link.post.body, link.post.markup) == [link.byte_offset]
      raise "Quote content changed" unless Digest::SHA256.hexdigest(link.post.body) == link.body_sha256
    end
    if ENV["CHECK_INLINE_PHOTOS"] == "yes"
      counts["inline_photo"] = 1
      inline = Post.find_by!("body LIKE ?", "Guest post%")
      photo = PostImage.where(post: inline).sole
      raise "Photo detached from body" unless inline.body == "Guest post · Café & sea\n{{photo:#{photo.id}}}\nUnder the bridge#{quote}"
      raise "Receipt lost inline photo" unless receipt.retained("inline_photo") == 1
    end
    if BoardMove.preserve_image_originals?
      raise "Lost retained originals" unless ImportedImageOriginal.count == 4
      raise "Unexpected portrait" unless Avatar.pluck(:jpeg_data).all? { |bytes| BoardImage.jpeg_size(bytes) == [128, 128] }
      raise "Metadata exposed on Rails" if (Avatar.pluck(:jpeg_data) + PostImage.pluck(:jpeg)).any? { |bytes| bytes.include?("PRIVATE-IMAGE-FIXTURE") }
    else
      raise "Retained images without consent" if ImportedImageOriginal.exists?
    end
    raise "Wrong binary contents" unless PostAttachment.all.map(&:verified_bytes).sort == archives.sort
    # Only the three previously downloadable fixture documents are cleared.
    # Held and active files stay quarantined throughout this rehearsal.
    released = PostAttachment.held.where(name: ["Field notes.zip", "Old photo.gif.bin", "Damaged photo.jpg.bin"])
    raise "Unexpected document count" unless released.update_all(released_at: Time.current) == 3
    settings_source = engine if ENV["CHECK_SITE_SETTINGS"] == "yes"
    result = BoardMove::Export.run(out, settings_source: settings_source)
    if ENV["CHECK_ACCESS_SNAPSHOT"] == "yes"
      original, retained = [], []
      BoardMove::Package.new(path).each { |row| original << row if BoardMove::AccessRecord.kind?(row) }
      BoardMove::Package.new(out).each do |row|
        next unless BoardMove::AccessRecord.kind?(row) && row["table"] == "previous_import"
        raise "Wrong access source" unless row.dig("data", "source") == engine
        retained << JSON.parse(row.dig("data", "record_json"))
      end
      raise "Original native access evidence changed" unless original.any? && original == retained
      puts "#{engine} matched all #{original.size} source access records after export"
    end
    counts.each do |kind, expected|
      raise "#{engine} #{kind} changed from #{expected} to #{result[kind]}" unless expected == result[kind]
    end
    puts "#{engine} passed native input, Rails rehearsal, import, privacy checks and full fixture export"
    raise ActiveRecord::Rollback
  end
end
