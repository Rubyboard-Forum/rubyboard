module BoardMove
  # Take the snapshot inside the same transaction as the import. The
  # receipt must survive later edits, file releases and retention cleanup.
  class ImportOutcomes
    MAPPED = {
      "forum" => Forum, "topic" => Topic, "post" => Post, "draft" => Draft,
      "mail_draft" => ImportedMailDraft, "mail_item" => ImportedMessage, "message" => PrivateMessage,
      "draft_file" => DraftFile, "mail_file" => ImportedMailFile, "image" => PostImage
    }.freeze
    OPTIONAL = %w[message mail_thread mail_item mail_draft mail_file draft draft_file poll_ballot history inline_photo quote_ref forum_alias topic_alias post_alias].freeze
    PREFERENCES = [MemberIgnore, MessageBlock, ConversationArchive, ConversationIgnore, ForumWatch, ForumMute, ReadMark].freeze

    def initialize(source, placed: 0, formats: nil, controls: 0, likes: 0, threads: 0)
      @threads = threads
      @likes = likes
      @controls = controls
      @formats = formats
      @placed = placed
      @source = source
      @links = ImportReference.where(source: source)
    end

    def measure(packaged)
      @packaged = packaged
      @access = ImportedAccessRecord.where(source: @source).group(:kind).count
      results = {}
      packaged.except("issue", "table").sort.each do |kind, total|
        next if total.zero?
        kept, held = retained(kind)
        skipped = total - kept
        unless held.between?(0, kept) && skipped >= 0 && (skipped.zero? || OPTIONAL.include?(kind))
          raise Invalid, "Cannot reconcile #{kind} totals"
        end
        results[kind] = { "received" => total, "retained" => kept, "held" => held, "skipped" => skipped }
      end
      results
    end

    private

    def ids(kind) = @links.where(kind: kind).select(:local_id)
    def members = ids("author")

    def retained(kind)
      # Excess native photos may have been stored as held attachments.
      # Native photos and post files share an ID space. Count each once.
      case kind
      when "image"
        held = attachment_count - @packaged.fetch("attachment", 0)
        [mapped(kind) + held, held]
      when "attachment"
        count = @packaged.fetch(kind)
        raise Invalid, "Cannot reconcile held files" if attachment_count < count
        [count, count]
      when "artwork", "artwork_variant", "artwork_link"
        images = ForumArtwork.where(source: @source)
        count = case kind
        when "artwork" then images.count
        when "artwork_variant" then ForumArtworkVariant.where(forum_artwork: images).count
        else ForumArtworkLink.where(forum_artwork: images).count
        end
        [count, kind == "artwork_link" ? 0 : count]
      when "draft_file", "mail_file"
        count = mapped(kind)
        [count, count]
      else
        [count_rows(kind), 0]
      end
    end

    def attachment_count
      @attachment_count ||= PostAttachment.where(id: ids("attachment"), released_at: nil).count
    end

    def mapped(kind)
      MAPPED.fetch(kind).where(id: ids(kind)).count
    end

    def restored_formats
      @links.where(kind: "post").in_batches(of: 500).sum do |batch|
        originals = batch.pluck(:local_id, :original_id).to_h
        Post.where(id: originals.keys).pluck(:id, :markup).count do |id, markup|
          markup == @formats.original(originals.fetch(id))
        end
      end
    end

    def count_rows(kind)
      case kind
      when "inbox_record" then ImportedInboxRecord.where(source: @source).count
      when "help_record" then ImportedHelpRecord.where(source: @source).count
      when "calendar_record" then ImportedCalendarRecord.where(source: @source).count
      when "notice_record" then ImportedNoticeRecord.where(source: @source).count
      when "reason_record" then ImportedReasonRecord.where(source: @source).count
      when "activity_record" then ImportedActivityRecord.where(source: @source).count
      when "smiley_record" then ImportedSmileyRecord.where(source: @source).count
      when "forum_rule" then ForumRule.where(source: @source).count
      when "rank" then ImportedRank.where(source: @source).count
      when "rank_holder" then ImportedRankHolder.where(imported_rank: ImportedRank.where(source: @source)).count
      when "board_pin" then Topic.where(id: ids("topic"), board_pin: true).count
      when *DiscussionLink::KINDS then LegacyAlias.where(batch: @source, kind: DiscussionLink::TARGETS.fetch(kind)).count
      when MailThreads::KIND then @threads
      when PostLikes::KIND then @likes
      when PostControls::KIND then @controls
      when PostRendering::KIND then @formats.rendering.size
      when "post_format" then restored_formats
      when "inline_photo" then @placed
      when "quote_ref" then PostCitation.where(post_id: ids("post")).count
      when "section" then Category.where(id: ids("category")).count
      when "branch" then mapped("forum")
      when "member" then ArchiveIdentity.where(member_id: members).count
      when "site_settings" then ImportedSiteSetting.where(source: @source).count
      when "mail_folder" then ImportedMailFolder.where(member_id: members, declared: true).count
      when "contact" then MemberContact.where(member_id: members, peer_id: members).count
      when "display" then ArchiveIdentity.where(member_id: members).where.not(display_settings: nil).count
      when "avatar" then Avatar.where(member_id: members).count
      when "profile", "profile_archive"
        ImportedProfileValue.where(member_id: members, archived: kind == "profile_archive").count
      when "saved_search" then SavedSearch.where(member_id: members).count
      when "follow" then TopicFollow.where(member_id: members).count
      when "preference" then PREFERENCES.sum { |model| model.where(member_id: members).count }
      when "history" then ImportedHistory.where(source: @source).count + MemberNote.where(source: @source).count
      when "edit" then HistoricalPostEdit.where(post_id: ids("post")).count
      when "poll" then Poll.where(topic_id: ids("topic")).count
      when "poll_ballot" then HistoricalPollVote.where(poll_id: Poll.where(topic_id: ids("topic")).select(:id)).count
      when *AccessRecord::KINDS then @access.fetch(kind, 0)
      else mapped(kind)
      end
    end
  end
end
