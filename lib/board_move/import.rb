require "stringio"
require_relative "mail_thread_archive"
require_relative "post_render_archive"

module BoardMove
  class Import < BoardTransfer::Import
    attr_reader :package, :issues, :outcomes

    def initialize(path, source:, message_history: "recent")
      @package = Package.new(path)
      @history = MessageHistory.new(message_history)
      @preserve_image_originals = BoardMove.preserve_image_originals?
      @mail = MailArchive.new(source)
      @sections, @branches, @issues = {}, {}, []
      @addresses = DiscussionLinks.new(source, @issues)
      @photo_layout = PhotoLayout.new
      @citations = CitationArchive.new(source, @issues)
      @drafts = DraftArchive.new(source, @issues)
      @access = AccessImport.new(source)
      @preferences = Preferences.new(source)
      @edits = EditImport.new(source)
      @staff_history = HistoryImport.new(source)
      super(package.discussions, source: source)
    end

    def approval
      inputs = [package.approval, @source, ApplicationRecord.connection_db_config.database, @history.approval_input,
        @drafts.approval_input, @staff_history.approval_input, @addresses.approval_input]
      inputs << "preserve_image_originals" if @preserve_image_originals
      Digest::SHA256.hexdigest(inputs.to_json)
    end

    private

    def add_post(row)
      super(row.merge(package.post_formats.attributes(row)))
    end

    def save_discussion!(record) = record.save!(context: :migration)
    def post_limit = 100_000

    def post_markup(row) = row.fetch("markup")
    def post_flags(row)
      id = row.fetch("id")
      package.post_controls.flags(id).merge(package.post_formats.render_flags(id))
    end

    def review_retention(row)
      @addresses.review(row) if DiscussionLink::KINDS.include?(row["type"])
      @drafts.review(row) if row["type"] == "draft"
      @history.review(package.engine, row)
      @staff_history.review(row.fetch("record")) if row["type"] == "history"
    end

    def prepare_import
      package.each do |row|
        review_retention(row) unless @retention_reviewed
        case row["type"]
        when *AccessRecord::KINDS then @access.add(row)
        when "section"
          category = Category.new(name: row.fetch("name"), position: integer(row, "position"))
          save_discussion!(category)
          id = integer(row, "id", 1)
          remember("category", id, category.id)
          @sections[id] = category
        when "branch"
          id = integer(row, "id", 1)
          raise Invalid, "Duplicate forum in hierarchy" if @branches.key?(id)
          @branches[id] = row
        when "member" then add_identity(row)
        when "issue" then @issues << row.slice("kind", "id", "reason")
        end
      end
      raise Invalid, "Unsupported source engine" unless ENGINES.include?(package.engine) || package.engine == "rubyboard"
    end

    def add_identity(row)
      id = integer(row, "id", 1)
      raise Invalid, "Repeated member #{id}" if authors.key?(id)
      handle = row.fetch("name")
      original = row.fetch("original_name", handle)
      raise Invalid, "Missing handle" unless handle.is_a?(String) && handle.strip.present?
      raise Invalid, "Invalid original member name" unless original.is_a?(String) && original.strip.present? && !original.include?("\0")
      local_id = author({ "author" => id, "name" => handle }, original_name: original)
      member = Member.find(local_id)
      member.update!(created_at: timestamp(row), signature: row["signature"].to_s.first(160),
        receive_private_messages: BoardMove.receive_private_messages?(row), show_online: false,
        **AccountFields.reading(row["account_fields"]))
      identity = ArchiveIdentity.new(member: member, contact: MemberEvidence.contact(row["email"]), earlier_name: row["earlier_name"],
        account_fields: row["account_fields"],
        signature: row["archived_signature"] || row["signature"], status: row.fetch("status"))
      identity.signature_hidden = true if row["archived_signature"] && row["signature"] == ""
      identity.save!
    end

    def finish_import
      raise Invalid, "Discussions changed" unless reader.digest == package.discussion_digest
      @links = ImportReference.where(source: @source, kind: "forum").pluck(:original_id, :local_id).to_h
      raise Invalid, "Incomplete forum hierarchy" unless @links.keys.sort == @branches.keys.sort
      @access.apply!(authors: authors, forums: @links)
      arrange_forums
      @category.destroy! unless Forum.exists?(category_id: @category.id)
      searches = SavedSearches.new(@source, authors) if package.counts["saved_search"].positive?
      contacts = nil
      ranks = RankArchive.new(@source, authors)
      artwork = ArtworkArchive.new(package, @source, @links)
      tables = {}
      captured = {}
      notices = 0
      native_notices = 0
      @historical_polls = {}
      @direct_ids = Set.new
      @mail_items = {}
      poll_ballots = Hash.new { |hash, key| hash[key] = [] }
      package.each do |row|
        case row["type"]
        when "help_record" then ImportedHelpRecord.import!(row, source: @source)
        when "calendar_record" then ImportedCalendarRecord.import!(row, source: @source)
        when "notice_record" then ImportedNoticeRecord.import!(row, source: @source)
        when "reason_record" then ImportedReasonRecord.import!(row, source: @source)
        when "activity_record" then ImportedActivityRecord.import!(row, source: @source)
        when "smiley_record" then ImportedSmileyRecord.import!(row, source: @source)
        when "forum_rule"
          local_forum = @links.fetch(row["forum"]) { raise Invalid, "Rules refer to a missing forum" } if row["forum"].positive?
          ForumRule.import!(row, source: @source, forum_id: local_forum)
        when "rank", "rank_holder" then ranks.add(row)
        when "artwork", "artwork_variant", "artwork_link" then artwork.add(row)
        when "table" then Inventory.add_table!(tables, row, captured)
        when *DiscussionLink::KINDS then @addresses.add(row)
        when "site_settings" then ImportedSiteSetting.import!(row, source: @source, issues: @issues)
        when "mail_folder" then @mail.import_folder!(row, authors: authors)
        when "inbox_record"
          ImportedInboxRecord.import!(row, source: @source, member_id: inbox_participant(row, "member"),
            peer_id: row["peer"] && inbox_participant(row, "peer"))
        when "contact" then (contacts ||= ContactImport.new(authors)).add(row)
        when "display"
          MemberDisplay.import!(row, authors: authors, issues: @issues)
          alerts = row.dig("settings", "alerts")
          notices += 1 if alerts
          native_notices += 1 if Inventory.notification_table?(package.engine, alerts)
        when "saved_search" then searches.add(row)
        when "profile", "profile_archive" then ImportedProfileValue.import!(row, authors: authors, source_engine: package.engine)
        when "preference" then @preferences.apply(row)
        when "draft" then @drafts.add(row) { |id, local_id| remember("draft", id, local_id) }
        when "poll" then add_poll(row)
        when "poll_ballot" then poll_ballots[row["topic"]] << row
        when "follow"
          TopicFollow.create!(member_id: account(row, "member"), topic_id: local("topic", row),
            kind: row.fetch("kind"))
        when "message", "mail_item" then add_message(row)
        when "history" then @staff_history.add(row.fetch("record"), issues: @issues)
        when "edit" then @edits.add(row)
        when "inline_photo" then @photo_layout.add(row)
        when "quote_ref" then @citations.add(row)
        when "image", "avatar" then add_image(row)
        when "attachment" then add_attachment(row)
        end
      end
      @addresses.flush
      catalog_models = [ImportedHelpRecord, ImportedCalendarRecord, ImportedActivityRecord, ImportedReasonRecord, ImportedNoticeRecord, ImportedSmileyRecord]
      catalog_models.each do |model|
        model.verify_catalogs!(source: @source) if package.counts["#{model.catalog_name}_record"].positive?
      end
      contacts&.flush
      if package.counts["mail_draft"].positive?
        MailDraftImport.new(@source, authors, @history, @issues).import(package) do |id, local_id|
          remember("mail_draft", id, local_id)
        end
      end
      if package.counts["draft_file"].positive?
        @drafts.files(package) { |id, local_id| remember("draft_file", id, local_id) }
      end
      import_mail_files if package.counts["mail_file"].positive?
      add_poll_ballots(poll_ballots)
      @citations.verify!
      placed = InlinePhotos.remap!(@source, layout: @photo_layout, engine: package.engine, formats: package.post_formats, issues: @issues)
      @citations.apply!
      thread_count = MailThreadArchive.restore(package.mail_threads, source: @source, issues: @issues)
      likes = PostLikeArchive.restore!(package.post_likes, source: @source, authors: authors)
      PostRenderArchive.verify!(@source, package.post_formats.rendering)
      saved_controls = PostControlArchive.new(@source, package.post_controls).restore!
      @outcomes = ImportOutcomes.new(@source, placed: placed, formats: package.post_formats, controls: saved_controls.delete("verified"), likes: likes, threads: thread_count).measure(package.counts)
      @outcomes[PostControls::KIND]&.merge!(saved_controls)
      catalog_models.each do |model|
        name = model.catalog_name
        outcome = @outcomes["#{name}_record"]
        next unless outcome
        outcome["kinds"] = model.where(source: @source).group(:kind).count
        outcome["native_tables"] = captured.fetch(name) if captured.key?(name)
      end
      if @outcomes["history"] && (captured["community"] || captured["history"])
        @outcomes["history"]["native_tables"] = Inventory.history_tables(package.engine, captured)
      end
      if @outcomes["rank"]
        @outcomes["rank"]["thresholds"] = ImportedRank.where(source: @source).where.not(minimum_posts: nil).count
      end
      if @outcomes["artwork"]
        ForumArtwork.where(source: @source).group(:kind).count.each do |kind, count|
          @outcomes["artwork"][kind] = count
        end
      end
      if notices.positive?
        @outcomes.fetch("display").merge!("alert_settings" => notices, "notification_rules" => native_notices)
      end
      MoveReceipt.create!(source: @source, engine: package.engine, checksum: package.approval,
        table_counts: tables, packaged: package.counts, outcomes: outcomes, renamed: renamed, exceptions: issues.size)
    end

    def arrange_forums
      pending = @branches.dup
      until pending.empty?
        ready = pending.reject { |_, row| pending.key?(integer(row, "parent")) }
        raise Invalid, "Forum hierarchy contains a cycle" if ready.empty?
        ready.each do |id, row|
          parent_id = integer(row, "parent")
          parent = parent_id.zero? ? nil : @links.fetch(parent_id)
          section = integer(row, "section")
          category = section.zero? ? @category : @sections.fetch(section)
          forum = Forum.find(@links.fetch(id))
          forum.assign_attributes(category: category, parent_id: parent, description: row.fetch("description"))
          save_discussion!(forum)
          forum.update_column(:position, integer(row, "position"))
          pending.delete(id)
        end
      end
    end

    def add_poll(row)
      topic = Topic.find(local("topic", row))
      counts, options, question = row.fetch_values("counts", "options", "question")
      unless HistoricalPollFormat.valid?(question, options, counts)
        raise Invalid, "Invalid or oversized historical poll for topic #{row['topic']}"
      end
      attributes = { topic: topic, member: topic.posts.first.member, question: question,
        options: options, historical_counts: counts, created_at: timestamp(row), closed_at: Time.current }
      if HistoricalPollFormat.valid_guest_voters?(row["guest_voters"], counts)
        attributes[:historical_guest_voters] = row["guest_voters"]
      else
        @issues << { "kind" => "poll_ballot", "id" => row["topic"], "reason" => "invalid anonymous voter total omitted" }
      end
      if HistoricalPollFormat.valid_max_choices?(row["max_choices"], options)
        attributes[:historical_max_choices] = row["max_choices"]
      else
        @issues << { "kind" => "poll", "id" => row["topic"], "reason" => "invalid historical selection limit omitted" }
      end
      @historical_polls[row["topic"]] = Poll.create!(**attributes)
    end

    def add_poll_ballots(by_topic)
      eligible = ArchiveIdentity.where(member_id: authors.values).where.not(status: "guest").pluck(:member_id).to_set
      by_topic.each do |topic, rows|
        poll = @historical_polls[topic]
        unless poll
          @issues << { "kind" => "poll_ballot", "id" => topic, "reason" => "ballots for an unavailable poll omitted" }
          next
        end
        ballots = HistoricalPollFormat::Ballots.new(poll.historical_counts)
        rows.each do |row|
          member = authors[row["member"]]
          ballots.add((member if eligible.include?(member)), row["choice"])
        end
        ballots.notices.each { |notice| @issues << { "kind" => "poll_ballot", "id" => topic, "reason" => notice } }
        next unless ballots.consistent?

        ballots.selections.each_slice(250) do |selections|
          HistoricalPollVote.insert_all!(selections.map { |member, choice| { poll_id: poll.id, member_id: member, choice: choice } })
        end
      end
    end

    def add_message(row)
      if row["type"] == "mail_item"
        native_id = integer(row, "id", 1)
        raise Invalid, "Duplicate mail item" if @mail_items.key?(native_id)
        @mail_items[native_id] = nil
      elsif !@direct_ids.add?(integer(row, "id", 1))
        raise Invalid, "Duplicate direct message"
      end
      time = timestamp(row)
      if (reason = @history.exclusion(package.engine, row))
        @issues << { "kind" => row["type"], "id" => row["id"], "reason" => reason }
        return
      end
      deadline = @history.window(package.engine, row)
      item = MailItem.validate!(MailItem.expand(row))
      item = MailItem.remap(item) { |id| authors.fetch(id) { raise Invalid, "Unknown message participant" } }
      participants = [item["sender"], *item["recipients"].map { |copy| copy["member"] }].uniq
      unless ArchiveIdentity.where(member_id: participants).where.not(status: "guest").count == participants.size
        raise Invalid, "Invalid message participant"
      end
      subject = row["subject"]
      unless MessageSubject.valid?(subject)
        @issues << { "kind" => "message_subject", "id" => row["id"], "reason" => "invalid subject omitted" }
        subject = nil
      end
      if row["type"] == "mail_item"
        expires_at = deadline || time + PrivateMessage::RETENTION
        letter = @mail.import!(item, expires_at: expires_at, created_at: time, subject: subject)
        @mail_items[native_id] = letter.id
        return remember("mail_item", native_id, letter.id)
      end
      raise Invalid, "Self-addressed private message" unless MailItem.direct?(item)
      message = PrivateMessage.new(sender_id: item.fetch("sender"), recipient_id: item.fetch("recipients").first.fetch("member"),
        submission_key: SecureRandom.hex(16), body: row.fetch("body"), created_at: time,
        subject: (subject if MessageSubject.present?(subject)),
        source_details: row["details"], imported_until: deadline, **@history.read_status(row, time))
      message.save!(context: :migration)
      remember("message", integer(row, "id", 1), message.id)
    end

    def import_mail_files
      seen = Set.new
      # File records may appear before their parent envelope. A second
      # checksummed pass avoids retaining the package's file metadata in RAM.
      package.each do |row|
        next unless row["type"] == "mail_file"
        MailFile.validate!(row)
        id = integer(row, "id", 1)
        raise Invalid, "Duplicate private mail file" unless seen.add?(id)
        bytes = package.bytes(row)
        letter_id = @mail_items.fetch(integer(row, "mail", 1)) do
          raise Invalid, "Private file has no mail item"
        end
        unless letter_id
          @issues << { "kind" => "mail_file", "id" => id, "reason" => "parent mail excluded by retention; file omitted" }
          next
        end

        letter = ImportedMessage.find(letter_id)
        time = row["time"].nil? ? Time.current : timestamp(row)
        # Publication authority belongs to the new board. Always re-hold.
        file = ImportedMailFile.hold!(message: letter, name: row.fetch("name"), bytes: bytes,
          comment: row["comment"], created_at: time, download_count: FileDownloads.read(row))
        remember("mail_file", id, file.id)
      end
    end

    def add_attachment(row)
      post = Post.find(local("post", row))
      bytes = package.bytes(row)
      MediaBudget.check!(bytes.bytesize)
      # Review is per installation. A source flag cannot publish files.
      name = row.fetch("name")
      attachment = PostAttachment.hold!(post, name, bytes,
        download_count: FileDownloads.read(row), source_file: SourceFile.read(row))
      id = integer(row, "id", 1)
      remember("attachment", id, attachment.id)
      if attachment.name != name
        @issues << { "kind" => "attachment", "id" => id, "reason" => "Attachment label normalized for display" }
      end
    end

    def add_image(row)
      avatar = row["type"] == "avatar"
      bytes = package.bytes(row)
      jpeg = BoardImage.process!(StringIO.new(bytes), avatar: avatar)
      MediaBudget.check!(jpeg.bytesize)
      if avatar
        member = Member.find(account(row, "member"))
        image = Avatar.create!(member: member, jpeg_data: jpeg)
        member.update!(avatar_version: SecureRandom.hex(12))
      else
        post = Post.find(local("post", row))
        if PostImage.where(post: post).count >= PostImage::PER_POST
          return hold_photo(post, row, jpeg, "Photo count exceeds post limit")
        end
        if PostImage.bytes_for(post.member) + jpeg.bytesize > PostImage::MEMBER_QUOTA
          return hold_photo(post, row, jpeg, "Photo allowance exceeded")
        end
        image = PostImage.create!(post: post, member: post.member, alt_text: row.fetch("alt"), jpeg: jpeg,
          download_count: FileDownloads.read(row), source_file: SourceFile.read(row))
        remember("image", integer(row, "id", 1), image.id)
      end
      ImportedImageOriginal.store!(image, bytes) if @preserve_image_originals
    end

    def hold_photo(post, row, jpeg, reason)
      # Only native boards share one ID space for photos and other files.
      # A RubyBoard image ID may already identify an unrelated attachment.
      raise Invalid, reason unless ENGINES.include?(package.engine)

      id = integer(row, "id", 1)
      attachment = PostAttachment.hold!(post, "Photo #{id}.jpg", jpeg,
        download_count: FileDownloads.read(row), source_file: SourceFile.read(row))
      remember("attachment", id, attachment.id)
      warning = "#{reason}, retained for file review"
      warning += "; original bytes omitted" if @preserve_image_originals
      @issues << { "kind" => "image", "id" => id, "reason" => warning }
    end

    def local(kind, row)
      ImportReference.find_by!(source: @source, kind: kind, original_id: integer(row, kind, 1)).local_id
    end

    def inbox_participant(row, field)
      id = account(row, field)
      raise Invalid, "Guest inbox participant" if ArchiveIdentity.exists?(member_id: id, status: "guest")
      id
    end

    def account(row, field)
      id = integer(row, field, 1)
      member_id = authors.fetch(id)
      raise Invalid, "Unverified source identity" unless ArchiveIdentity.exists?(member_id: member_id)
      member_id
    end

    def integer(row, field, min = 0)
      value = row.fetch(field)
      raise Invalid, "Invalid #{field}" unless value.is_a?(Integer) && value.between?(min, 2**63 - 1)
      value
    end

    def timestamp(row)
      value = integer(row, "time")
      raise Invalid, "Invalid time" if value > 4_294_967_295
      Time.at(value).utc
    end
  end
end
