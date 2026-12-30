require_relative "mail_thread_archive"
require_relative "post_render_archive"

module BoardMove
  class Export
    def self.run(path, settings_source: ENV["SITE_SETTINGS_SOURCE"])
      new(Package.new(path), settings_source: settings_source).run
    end

    def initialize(package, settings_source: nil)
      @package = package
      @settings_source = settings_source
      @preserve_image_originals = BoardMove.preserve_image_originals?
      @preserve_post_files = BoardMove.preserve_post_files?
    end

    def run
      ApplicationRecord.uncached do
        ApplicationRecord.transaction do
          @package.write("rubyboard") do
            BoardTransfer::Export.run(@package.discussions, ids: Forum.ids, include_private: true, preserve_markup: true)
            Inventory.rails(@package)
            site_settings
            RankArchive.export(@package)
            ArtworkArchive.export(@package)
            DiscussionLinks.export(@package)
            structure
            ForumRule.find_each do |rules|
              record = ForumRuleRecord.validate!(rules.transfer_row)
              @package.add("forum_rule", **record.except("type"))
            end
            ImportedHelpRecord.export(@package)
            ImportedCalendarRecord.export(@package)
            ImportedActivityRecord.export(@package)
            ImportedNoticeRecord.export(@package)
            ImportedSmileyRecord.export(@package)
            ReasonArchive.export(@package)
            identities
            ImportedProfileValue.export(@package)
            Preferences.export(@package)
            SavedSearches.export(@package) if SavedSearch.exists?
            ContactRecord.export(@package)
            ImportedInboxRecord.export(@package)
            DraftArchive.export(@package)
            AccessExport.new(@package).write
            EditExport.new(@package).write
            HistoryExport.new(@package).write
            conversations
            CitationArchive.export(@package)
            PostControlArchive.export(@package)
            PostRenderArchive.export(@package)
            PostLikeArchive.export(@package)
            media
          end
        end
      end
    end

    private

    # A destination has one public identity, even after several communities
    # were merged. Never choose an earlier board by import date or name.
    def site_settings
      if @settings_source
        source = ImportedSiteSetting.find_by(source: @settings_source)
        raise Invalid, "Unknown SITE_SETTINGS_SOURCE" unless source
        engine, fields = source.engine, source.fields
      else
        board = BoardSetting.current
        engine = "rubyboard"
        fields = board.slice(*SiteSettingsRecord::TEXT, *SiteSettingsRecord::PAGES)
          .merge(MemberClock.transfer(board.time_zone))
      end
      @package.add("site_settings", engine: engine, fields: SiteSettingsRecord.validate_fields!(fields))
      other = ImportedSiteSetting.count - (@settings_source ? 1 : 0)
      if other.positive?
        @package.add("issue", kind: "site_settings", id: 0,
          reason: "#{other} earlier settings snapshots excluded. Select an original with SITE_SETTINGS_SOURCE")
      end
    end

    def structure
      Category.find_each do |category|
        @package.add("section", id: category.id, name: category.name, position: category.position || category.id)
      end
      Forum.find_each do |forum|
        @package.add("branch", id: forum.id, section: forum.category_id, parent: forum.parent_id || 0,
          position: forum.position || forum.id, description: forum.description, access: forum.access_mode)
      end
    end

    def identities
      Member.find_in_batches do |members|
        archived = ArchiveIdentity.where(member_id: members).index_by(&:member_id)
        references = ImportReference.where(kind: "author", local_id: members.map(&:id)).index_by(&:local_id)
        members.each do |member|
          identity = archived[member.id]
          reference = references[member.id]
          pending = !member.closed? && !identity&.claimed_at?
          original_name = pending ? reference&.original_name : nil
          email = member.email || (pending ? identity&.contact : nil)
          historical_name = original_name.present? && original_name != member.name ? { original_name: original_name } : {}
          historical_name[:earlier_name] = identity.earlier_name if pending && identity&.earlier_name.present?
          unless member.closed? || identity&.status == "guest" || reference&.original_id&.negative?
            choices = member.attributes.slice(*AccountFields::DEFAULTS.keys)
            fields = AccountFields.with_choices(identity&.account_fields, choices)
            historical_name[:account_fields] = fields if fields
          end
          original = identity&.archived_signature_for(member)
          signature = { signature: member.signature.to_s }
          signature[:archived_signature] = original if original
          @package.add("member", id: member.id, name: member.name, time: member.created_at.to_i,
            **signature, email: MemberEvidence.contact(email),
            receive_private_messages: !member.closed? && identity&.status != "guest" && member.receive_private_messages?,
            status: identity_status(member, identity, reference), **historical_name)
          unless member.closed? || identity&.status == "guest" || reference&.original_id&.negative?
            MemberDisplay.export(@package, member, identity)
          end
        end
      end
    end

    def identity_status(member, identity, reference)
      return "restricted" if member.closed? || member.staff?
      return "guest" if reference&.original_id&.negative? || identity&.status == "guest"
      return identity.status if identity && !identity.claimed_at?

      member.login_allowed? ? "active" : "restricted"
    end

    def conversations
      topics = Post.select(:topic_id)
      poll_records(topics)
      TopicFollow.where(topic_id: topics).find_each do |follow|
        @package.add("follow", kind: follow.kind, topic: follow.topic_id, member: follow.member_id)
      end
      at = Time.current
      MailArchive.export(@package, at: at)
      direct_letters = DirectMailExport.new(@package, at: at)
      direct_letters.write
      MailThreadArchive.export(@package, direct_letters, at: at) if MailThreadLink.exists?
      ImportedMailDraft.available(at).find_each(batch_size: 20) do |draft|
        @package.add("mail_draft", **direct_letters.relink(draft.transfer(at: at)))
      end
      Post.removed.find_each { |post| @package.add("issue", kind: "post", id: post.id, reason: "removed") }
    end

    def poll_records(topics)
      guest_ids = ArchiveIdentity.where(status: "guest").pluck(:member_id).to_set
      Poll.where(topic_id: topics).find_each do |poll|
        totals = poll.results
        counts = poll.options.each_index.map { |index| totals.fetch(index + 1, 0) }
        unless HistoricalPollFormat.valid?(poll.question, poll.options, counts)
          @package.add("issue", kind: "poll", id: poll.topic_id, reason: "invalid or oversized historical poll; omitted")
          next
        end
        fields = { topic: poll.topic_id, question: poll.question, time: poll.created_at.to_i, options: poll.options, counts: counts }
        if poll.historical?
          fields[:guest_voters] = poll.historical_guest_voters if poll.historical_guest_voters
          fields[:max_choices] = poll.historical_max_choices if poll.historical_max_choices
        else
          fields[:max_choices] = 1
        end
        @package.add("poll", **fields)
        ballots = HistoricalPollFormat::Ballots.new(counts)
        (poll.historical? ? poll.historical_votes : poll.votes).find_each do |vote|
          next if guest_ids.include?(vote.member_id)

          ballots.add(vote.member_id, vote.choice)
        end
        ballots.notices.each { |notice| @package.add("issue", kind: "poll_ballot", id: poll.topic_id, reason: notice) }
        next unless ballots.consistent?

        ballots.selections.each do |member, choice|
          @package.add("poll_ballot", topic: poll.topic_id, member: member, choice: choice)
        end
      end
    end

    def media
      PostAttachment.where(post_id: Post.select(:id)).find_each(batch_size: 1) do |attachment|
        @package.image("attachment", attachment.verified_bytes, id: attachment.id, post: attachment.post_id,
          name: attachment.name, released: attachment.released_at.present?, downloads: attachment.download_count,
          **file_provenance(attachment))
      end
      InlinePhotos.export(@package)
      PostImage.where(post_id: Post.select(:id)).find_in_batches(batch_size: 10) do |images|
        local = @preserve_post_files ? local_uploads(images) : {}
        images.each do |image|
          bytes = original_or_processed(image, image.jpeg, "image", image.id)
          @package.image("image", bytes, id: image.id, post: image.post_id, alt: image.alt_text,
            downloads: image.download_count, **file_provenance(image, local[image.id]))
        end
      end
      Avatar.find_each(batch_size: 10) do |avatar|
        bytes = original_or_processed(avatar, avatar.jpeg_data, "avatar", avatar.member_id)
        @package.image("avatar", bytes, member: avatar.member_id)
      end
    end

    # An import sets created_at to the move time. Only use the RubyBoard
    # timestamp on local posts and images, never to fill an imported gap.
    def local_uploads(images)
      candidates = images.select { |image| image.source_file.nil? }
      return {} if candidates.empty?

      imported = ImportReference.where(kind: "image", local_id: candidates.map(&:id))
        .or(ImportReference.where(kind: "post", local_id: candidates.map(&:post_id)))
        .pluck(:kind, :local_id).to_set
      owners = Member.where(id: candidates.map(&:member_id), closed_at: nil).ids
      candidates.each_with_object({}) do |image, uploads|
        next if imported.include?(["image", image.id]) || imported.include?(["post", image.post_id])
        uploads[image.id] = { "uploaded" => image.created_at.to_i } if owners.include?(image.member_id)
      end
    end

    def file_provenance(record, fallback = nil)
      value = record.source_file
      value = fallback if value.nil?
      value.nil? ? {} : { source_file: SourceFile.validate!(value) }
    end

    def original_or_processed(image, processed, kind, id)
      return processed unless @preserve_image_originals

      original = ImportedImageOriginal.for_image(image)
      return processed unless original

      bytes = original.bytes_for(image)
      return bytes if bytes

      @package.add("issue", kind: kind, id: id, reason: "Original image no longer matches; processed JPEG retained")
      processed
    end
  end
end
