require_relative "native_history_store"
require_relative "native_group_mail"
require_relative "native_mail_identity"
require_relative "smf_history_details"
require_relative "native_topic_ratings"
require_relative "native_member_notes"
require_relative "native_member_visibility"

module BoardMove
  class NativeHistory
    DRAFT_KINDS = ProtectedDraft::TABLES.transform_values { |name| ["#{name}_head", "#{name}_part"].freeze }.freeze

    attr_reader :community_tables, :alert_tables, :staff_tables, :smf_detail_tables, :smf_case_tables
    attr_reader :mail_threads
    attr_reader :photo_locations, :quote_locations, :post_formats, :post_controls, :post_likes, :displays, :contacts, :site_settings, :discussion_links, :private_preferences, :folders, :poll_guest_counts, :mail_draft_deadlines

    def initialize(db, engine, package)
      @db, @engine, @package = db, engine, package
      @history_cutoff = Time.now.to_i
      @photo_locations = {}
      @quote_locations = {}
      @post_formats = {}
      @post_controls = {}
      @post_likes = {}
      @displays = {}
      @contacts = {}
      @member_notes = NativeMemberNotes.new(db, engine)
      @visibility = NativeMemberVisibility.new(db, engine)
      @alert_owners = AlertHistory::Owners.new(db, engine)
      @discussion_links = []
      @private_preferences = []
      @folders = []
      @signature_sequences = {}
      @evidence_sequences = {}
      @subject_sequences = {}
      @unresolved_subjects = 0
      @mail_draft_deadlines = []
      @mail_threads = NativeMailThreads::Reader.new(engine)
      @poll_fallback = NativePollFallback.new(db, engine)
      @poll_guest_counts = Hash.new { |hash, key| hash[key] = [] }
      @catalogs = {}
      @catalog_numbers = Hash.new(0)
      @draft_ranges = Hash.new { |hash, key| hash[key] = [] }
    end

    def export(members:, forums:, topics:, posts:, issue:, mail_files: nil, images: nil, post_files: nil, file_details: nil, hidden_parents: nil)
      links = { "actor" => members, "member" => members, "forum" => forums, "topic" => topics, "post" => posts }
      @package.history_key if @engine.start_with?("phpbb") && BoardMove.preserve_message_reports?
      @smf_details_reader = SmfHistoryDetails.new(@db, @engine)
      @smf_cases_reader = SmfCases.new(@db, @engine)
      @topic_ratings_reader = NativeTopicRatings.new(@db, @engine)
      if @db.table_names.include?(NativeHistoryStore::TABLE)
        @reader = NativeHistoryStore.new(@db, @engine, @package.history_key)
        @reader.read do |row|
          if ProtectedDraft::HEADS.include?(row["kind"])
            raise Invalid, "Mismatched draft profile" unless row["engine"] == @engine
            # A phpBB draft remains editable even when address recovery is
            # off. Enforce an existing cutoff whenever the native row matches.
            if BoardMove.preserve_drafts? || (@engine.start_with?("phpbb") && row["kind"] == "mail_draft_head")
              first = @reader.count
              last = first + row.dig("data", "parts")
              ranges = @draft_ranges[row["kind"]]
              if ranges.any? && ranges.last[1] + 1 == first
                ranges.last[1] = last
              else
                ranges << [first, last]
              end
            else
              issue.call("draft", row["id"], "Private draft remains encrypted. Review PRESERVE_DRAFTS before returning")
            end
          elsif ProtectedDraft::PARTS.include?(row["kind"])
            next
          elsif HistoryRecord::CATALOGS.key?(row["kind"])
            index_catalog_row(row)
          elsif row["kind"] == MemberVisibility::KIND
            raise Invalid, "Unbound visibility history"
          elsif row["kind"] == MemberVisibility::BINDING
            preferences = @visibility.retained(row, members: members, issue: issue)
            @package.add_history(preferences, preserved: true) if preferences
          elsif row["kind"] == MemberNotes::BINDING
            note = @member_notes.retained(row, members: members, issue: issue)
            @package.add_history(note, preserved: true) if note
          elsif row["kind"] == AlertHistory::OWNER
            @alert_owners.register(row, members)
          elsif AlertHistory::KINDS.include?(row["kind"])
            @package.add_history(@alert_owners.retained(row, issue), preserved: true)
          elsif row["kind"] == "forum_rule_original"
            raise Invalid, "Mismatched forum rules history" if row["engine"] != @engine
            @has_forum_rules = true
          elsif row["kind"] == "rank_original"
            raise Invalid, "Mismatched rank history" if row["engine"] != @engine
            @has_ranks = true
          elsif row["kind"] == "smf_icon_pair"
            raise Invalid, "Mismatched icon history" if row["engine"] != @engine
            @has_icon_pairs = true
          elsif row["kind"] == "artwork_original"
            raise Invalid, "Mismatched artwork source" if row["engine"] != @engine
            @has_artwork = true
          elsif row["kind"] == "profile_archive"
            raise Invalid, "Mismatched profile source" if row["engine"] != @engine
            @has_profiles = true
          elsif [ProtectedImage::HEAD, ProtectedImage::PART].include?(row["kind"])
            raise Invalid, "Mismatched original image source" if row["engine"] != @engine
            images&.register(row, @reader.count) if row["kind"] == ProtectedImage::HEAD
          elsif row["kind"] == NativeFileDetails::KIND
            file_details&.register(row, @reader.count)
          elsif [ProtectedPostFile::HEAD, ProtectedPostFile::PART].include?(row["kind"])
            raise Invalid, "Mismatched held post file source" if row["engine"] != @engine
            if row["kind"] == ProtectedPostFile::HEAD
              @has_post_files = true
              post_files&.register(row)
            end
          elsif [ProtectedMailFile::HEAD, ProtectedMailFile::PART].include?(row["kind"])
            raise Invalid, "Mismatched private file source" if row["engine"] != @engine
            @has_mail_files = true
            mail_files&.register(row) if row["kind"] == ProtectedMailFile::HEAD
          elsif row["kind"] == NativeMailThreads::KIND
            @mail_threads.register(row)
          elsif row["kind"] == NativeMailDeadline::KIND
            @deadline_reader ||= NativeMailDeadline::Reader.new(@db, @engine)
            @deadline_reader.register(row, @reader.count)
          elsif row["kind"] == NativeMailFiling::KIND
            @filing_reader ||= NativeMailFiling.new(@db, @engine)
            @filing_reader.register(row, @reader.count)
          elsif row["kind"] == NativeMailReadTime::KIND
            @read_time_reader ||= NativeMailReadTime.new(@db, @engine)
            @read_time_reader.register(row, @reader.count)
          elsif row["kind"] == NativeMailReceipts::KIND
            @receipt_reader ||= NativeMailReceipts.new(@db, @engine)
            @receipt_reader.register(row, @reader.count)
          elsif row["kind"] == NativeMailDelivery::KIND
            @delivery_reader ||= NativeMailDelivery.new(@db, @engine)
            @delivery_reader.register(row, @reader.count)
          elsif row["kind"] == NativeMailDetails::KIND
            @details_reader ||= NativeMailDetails.new(@db, @engine)
            @details_reader.register(row, @reader.count)
          elsif row["kind"] == "mail_subject"
            raise Invalid, "Mismatched private subject profile" if row["engine"] != @engine
            HistoryRecord.mail_subject_binding(row).fetch("ids").each do |id|
              # Never choose between archives that both claim this mailbox row.
              @subject_sequences[id] = @subject_sequences.key?(id) ? false : @reader.count
            end
            @unresolved_subjects += 1
          elsif row["kind"] == NativeUndeliverableMail::KIND
            raise Invalid, "Mismatched undeliverable mail profile" if row["engine"] != @engine
            @has_undeliverable_mail = true
          elsif row["kind"] == "group_mail"
            raise Invalid, "Mismatched group mail source" if row["engine"] != @engine
            @has_group_mail = true
          elsif row["kind"] == "mail_folder"
            raise Invalid, "Mismatched private folder" if row["engine"] != @engine
            @folders << row
          elsif row["kind"] == "private_preference"
            raise Invalid, "Mismatched private preference" if row["engine"] != @engine
            @private_preferences << row
          elsif row["kind"] == NativeMailDraftDeadline::KIND
            raise Invalid, "Mismatched private draft deadline profile" if row["engine"] != @engine
            if members.include?(row["member"])
              @mail_draft_deadlines << row
            else
              issue.call("mail_draft", row["id"], "Protected private draft deadline refers to an excluded owner")
            end
          elsif NativePollFallback::KINDS.include?(row["kind"])
            @poll_fallback.index(row, @reader.count)
          elsif row["kind"] == NativePollMetadata::KIND
            raise Invalid, "Mismatched protected poll profile" if row["engine"] != @engine
            if topics.include?(row["topic"])
              @poll_guest_counts[row["topic"]] << row.fetch("data")
            else
              issue.call("poll_ballot", row["topic"], "Protected anonymous voter total refers to an excluded topic")
            end
          elsif row["kind"] == "discussion_link"
            raise Invalid, "Mismatched earlier address" if row["engine"] != @engine
            @discussion_links << row
          elsif row["kind"] == "site_settings"
            raise Invalid, "Conflicting protected board settings" if @site_settings || row["engine"] != @engine
            @site_settings = row.fetch("data")
          elsif row["kind"] == "inbox_original"
            raise Invalid, "Mismatched inbox archive" if row["engine"] != @engine
            @has_inbox_records = true
          elsif row["kind"] == "member_contact"
            pair = [row["member"], row.dig("data", "peer")]
            if pair.all? { |id| members.include?(id) } && row["engine"] == @engine
              raise Invalid, "Duplicate protected contact" if @contacts.key?(pair)
              @contacts[pair] = row.fetch("data")
            else
              issue.call("contact", row["member"], "Private contact refers to an excluded account")
            end
          elsif row["kind"] == MemberEvidence::KIND
            raise Invalid, "Mismatched account profile" unless row["engine"] == @engine
            id = row.fetch("member")
            if members.include?(id) && !@evidence_sequences.key?(id)
              @evidence_sequences[id] = @reader.count
            else
              @evidence_sequences[id] = nil
              issue.call(MemberEvidence::KIND, id, "Original has no unique included owner")
            end
          elsif row["kind"] == SignatureRecord::KIND
            raise Invalid, "Mismatched signature profile" unless row["engine"] == @engine
            id = row.fetch("member")
            if members.include?(id) && !@signature_sequences.key?(id)
              @signature_sequences[id] = @reader.count
            else
              @signature_sequences[id] = nil
              issue.call("signature", id, "Original has no unique included owner")
            end
          elsif row["kind"] == "member_display"
            if members.include?(row["member"]) && row["engine"] == @engine
              raise Invalid, "Duplicate protected display settings" if @displays.key?(row["member"])
              @displays[row["member"]] = row.fetch("data")
            else
              issue.call("display", row["member"], "Display settings refer to an excluded account")
            end
          elsif row["kind"] == PostLikes::KIND
            raise Invalid, "Mismatched protected post thanks profile" unless row["engine"] == @engine
            pair = row.values_at("post", "member")
            if !posts.include?(pair.first) || !members.include?(pair.last)
              issue.call(PostLikes::KIND, pair.first, "Post thanks refer to an excluded post or member")
            elsif @post_likes.key?(pair)
              @post_likes[pair] = nil
            else
              @post_likes[pair] = row.slice("data", "time")
            end
          elsif row["kind"] == PostControls::KIND
            raise Invalid, "Mismatched protected post controls profile" unless row["engine"] == @engine
            post = row.fetch("post")
            if !posts.include?(post)
              issue.call("post_control", post, "Protected controls refer to an excluded post")
            elsif @post_controls.key?(post)
              @post_controls[post] = nil
              issue.call("post_control", post, "Conflicting protected controls. Keeping native settings")
            else
              @post_controls[post] = row.fetch("data")
            end
          elsif row["kind"] == NativePostFormats::KIND
            raise Invalid, "Mismatched protected post format profile" unless row["engine"] == @engine
            post = row.fetch("post")
            if !posts.include?(post)
              issue.call("post_format", post, "Protected format refers to an excluded post")
            elsif @post_formats.key?(post)
              @post_formats[post] = nil
              issue.call("post_format", post, "Conflicting protected format proofs; native format retained")
            else
              @post_formats[post] = row.fetch("data")
            end
          elsif row["kind"] == "quote_location"
            if posts.include?(row["post"]) && posts.include?(row.dig("data", "target")) && row["engine"] == @engine
              (@quote_locations[row["post"]] ||= []) << row.fetch("data")
            else
              issue.call("quote_ref", row["post"], "Quote refers to an excluded post")
            end
          elsif row["kind"] == "photo_location"
            if posts.include?(row["post"]) && row["engine"] == @engine
              (@photo_locations[row["post"]] ||= []) << row.fetch("data")
            else
              issue.call("inline_photo", row["post"], "Photo location refers to an excluded post")
            end
          elsif row["kind"] == NativeTopicRatings::BINDING
            @topic_ratings_reader.register_binding(row)
          elsif row["kind"] == NativeTopicRatings::KIND
            @package.add_history(@topic_ratings_reader.retained(row, links: links, issue: issue), preserved: true)
          elsif row["kind"] == SmfCases::BINDING
            @smf_cases_reader.register_binding(row)
          elsif SmfCases::KINDS.include?(row["kind"])
            @package.add_history(@smf_cases_reader.retained(row, posts: posts, issue: issue), preserved: true)
          elsif row["kind"] == SmfHistoryDetails::BINDING
            @smf_details_reader.register_binding(row)
          elsif SmfHistoryDetails::KINDS.include?(row["kind"])
            @package.add_history(@smf_details_reader.retained(row, links: links, issue: issue), preserved: true)
          else
            @package.add_history(retained_links(row, links), preserved: true)
          end
        end
      end
      @member_notes.capture(@package, members: members, issue: issue)
      @visibility.capture(@package, members: members, issue: issue)
      @alert_tables = AlertHistory.new(@db, @engine).export(@package, links: links)
      @smf_detail_tables = @smf_details_reader.export(@package, links: links)
      WatchHistory.new(@db, @engine).export(@package, links: links)
      @community_tables = CommunityHistory.new(@db, @engine).export(@package, links: links, skip: @topic_ratings_reader.method(:suppress?))
      @staff_tables = StaffHistory.new(@db, @engine, issue: issue).export(@package)
      origin = SecureRandom.hex(16)
      @smf_case_tables = @smf_cases_reader.export(@package, origin: origin, posts: posts, issue: issue)
      adapter.read(issue: issue) do |fields|
        begin
          row = HistoryRecord.build(fields, engine: @engine, origin: origin)
        rescue Invalid
          issue.call("history", fields["id"], "invalid or oversized native history, inspect source")
          next
        end
        retained = retained_links(row, links)
        accepted = @package.add_history(retained, preserved: true)
        # Only index newly observed native records. An earlier imported
        # archive can contain a numerically identical, unrelated post.
        if accepted && hidden_parents && HiddenFile.parent?(retained) && !posts.include?(row["id"])
          raise Invalid, "Duplicate historical native post" if hidden_parents.key?(row["id"])
          hidden_parents[row["id"]] = HiddenFile.parent_reference(retained)
        end
      end
    end

    def prepare
      @store = NativeHistoryStore.new(@db, @engine, @package.history_key).read(writing: true) do |row|
        @has_site_settings = true if row["kind"] == "site_settings"
        remember_inbox_record(row) if row["kind"] == "inbox_original"
        index_catalog_row(row) if HistoryRecord::CATALOGS.key?(row["kind"])
      end
    end

    def write(row, accounts:, forums:, topics:, posts:, issue:)
      if HistoryRecord.expired?(row, @history_cutoff)
        issue.call("history", row["id"], "historical evidence expired before import")
        return
      end
      if row["kind"] == MemberVisibility::KIND
        return @visibility.write(row, accounts: accounts, store: @store)
      end
      if MemberNotes::KINDS.include?(row["kind"])
        return @member_notes.write(row, accounts: accounts, store: @store, issue: issue)
      end
      if row["kind"] == NativeTopicRatings::KIND
        @topic_ratings_writer ||= NativeTopicRatings::Writer.new(@db, @engine, @store, issue: issue)
        return @topic_ratings_writer.add(row, accounts: accounts, topics: topics)
      end
      if SmfCases::KINDS.include?(row["kind"])
        @smf_cases_writer ||= SmfCases.new(@db, @engine)
        return @smf_cases_writer.write(row, posts: posts, store: @store, issue: issue)
      end
      if SmfHistoryDetails::KINDS.include?(row["kind"])
        @smf_details_writer ||= SmfHistoryDetails::Writer.new(@db, @engine, @store, issue: issue)
        return @smf_details_writer.add(row, accounts: accounts, forums: forums, posts: posts)
      end
      links = { "actor" => accounts.ids, "member" => accounts.ids, "forum" => forums, "topic" => topics, "post" => posts }
      mapped = HistoryRecord.remap(row) do |key, id|
        next if %w[actor member].include?(key) && accounts.guest?("author" => id)
        links.fetch(key)[id]
      end
      @alert_owners.save(@store, mapped, accounts) if AlertHistory::KINDS.include?(mapped["kind"])
      @store.append(mapped)
    end

    def prepared? = !@store.nil?

    # Keep these IDs entirely within the source snapshot. They are never
    # candidates for a local group, an account hold or a forum grant.
    def save_access_snapshot(rows)
      raise Invalid, "Prepare protected history before saving access records" unless prepared?
      AccessSnapshot.each_record(rows, engine: @package.engine, approval: @package.approval) do |row|
        @store.append(row)
      end
    end

    def save_member_evidence(member, data)
      @evidence_origin ||= SecureRandom.hex(16)
      row = { "kind" => MemberEvidence::KIND, "table" => MemberEvidence::KIND, "id" => member,
        "member" => member, "time" => 0, "data" => data }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @evidence_origin))
    end

    def member_evidence_claimed?(id) = @evidence_sequences.key?(id)

    def member_evidence(ids)
      sequences = @evidence_sequences.slice(*ids).compact
      sequences.empty? ? {} : @reader.member_evidence(sequences)
    end

    def save_signature(member, baseline, original)
      @signature_origin ||= SecureRandom.hex(16)
      row = { "kind" => SignatureRecord::KIND, "table" => SignatureRecord::KIND, "id" => member,
        "member" => member, "time" => 0, "data" => { "baseline" => baseline, "original" => original } }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @signature_origin))
    end

    def signature?(id) = !!@signature_sequences[id]

    def signature(id)
      sequence = @signature_sequences[id]
      @reader.member_signature(sequence, id) if sequence
    end

    def restore_mail_smileys(mail, ids:)
      return :unselected unless BoardMove.restore_mail_smileys?
      requested = NativeMailSmileys.requested(mail["details"])
      return :unknown if requested.nil?
      @mail_smileys ||= NativeMailSmileys.new(@db, @engine)
      return :unsupported unless @mail_smileys.supported?
      return :history_needed if requested && !prepared?
      @subject_identity ||= NativeMailIdentity.new(@db, @engine)
      return :unverified unless @subject_identity.capture(mail, ids: ids)
      return :unverified unless @mail_smileys.apply(ids, requested)
      requested ? :enabled : :disabled
    end

    def save_mail_deadline(mail, ids:, expires:, restored_smileys: false)
      return false unless prepared?
      @subject_identity ||= NativeMailIdentity.new(@db, @engine)
      binding = @subject_identity.capture(mail, ids: ids)
      return false unless binding
      unless mail.fetch("imported_until", expires) == expires && HistoryRecord.timestamp?(expires) &&
          expires > mail.fetch("time") && expires <= Time.now.to_i + 180 * 86_400
        raise Invalid, "Invalid private mail deadline"
      end
      @mail_deadline_origin ||= SecureRandom.hex(16)
      row = { "kind" => NativeMailDeadline::KIND, "table" => NativeMailDeadline::TABLE, "id" => binding["ids"].first,
        "member" => mail.fetch("sender"), "time" => mail.fetch("time"),
        "data" => { "cutoff" => expires, "binding" => JSON.generate(binding) } }
      entry = HistoryRecord.build(row, engine: @engine, origin: @mail_deadline_origin)
      @store.append(entry)
      yield entry if block_given?
      if mail.key?("details")
        @details_writer ||= NativeMailDetails.new(@db, @engine)
        @details_writer.save(mail.fetch("details"), binding: binding, expires: expires, store: @store, restored_smileys: restored_smileys)
      end
      true
    end

    def recover_mail_details(mail, ids:, cutoff:)
      @details_reader&.recover(@reader, mail, ids: ids, cutoff: cutoff)
    end

    def unresolved_mail_details = @details_reader&.unresolved.to_i

    def mybb_copy_set(id, sender, time)
      @deadline_reader&.mybb_copy_set(id, sender, time)
    end

    def recover_mail_deadline(mail, ids:, &verified)
      @deadline_reader ? @deadline_reader.recover(@reader, mail, ids: ids, &verified) : [:unbound, nil]
    end

    def save_mail_thread(child, root, expires:)
      @thread_origin ||= SecureRandom.hex(16)
      @thread_count = @thread_count.to_i + 1
      row = { "kind" => NativeMailThreads::KIND, "table" => NativeMailThreads::TABLE, "id" => @thread_count,
        "time" => 0, "expires" => expires, "data" => { "child" => child, "root" => root } }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @thread_origin))
    end

    def save_mail_filing(mail, ids:, expires:, issue:)
      return [] unless prepared? && (mail["sent_labels"] || mail.fetch("recipients").any? { |copy| copy["labels"] })
      @filing_writer ||= NativeMailFiling.new(@db, @engine)
      @filing_writer.save(mail, ids: ids, expires: expires, issue: issue, store: @store)
    end

    def recover_mail_filing(mail, ids:, adapter:, issue:, cutoff:)
      @filing_reader&.recover(@reader, mail, ids: ids, adapter: adapter, issue: issue, cutoff: cutoff)
    end

    def unresolved_filings = @filing_reader&.unresolved.to_i

    def save_mail_read_times(mail, ids:, expires:, issue:)
      return [] unless prepared? && mail.fetch("recipients").any? { |copy| copy["read_at"] }
      @read_time_writer ||= NativeMailReadTime.new(@db, @engine)
      @read_time_writer.save(mail, ids: ids, expires: expires, issue: issue, store: @store)
    end

    def recover_mail_read_times(mail, ids:, issue:, cutoff:)
      @read_time_reader&.recover(@reader, mail, ids: ids, issue: issue, cutoff: cutoff)
    end

    def unresolved_read_times = @read_time_reader&.unresolved.to_i

    def save_mail_receipts(mail, ids:, expires:, issue:)
      return [] unless prepared? && NativeMailReceipts.requested?(mail)
      @receipt_writer ||= NativeMailReceipts.new(@db, @engine)
      @receipt_writer.save(mail, ids: ids, expires: expires, issue: issue, store: @store)
    end

    def recover_mail_receipts(mail, ids:, adapter:, issue:, cutoff:)
      @receipt_reader&.recover(@reader, mail, ids: ids, adapter: adapter, issue: issue, cutoff: cutoff)
    end

    def unresolved_mail_receipts = @receipt_reader&.unresolved.to_i

    def save_mail_delivery(mail, ids:, expires:, issue:)
      return [] unless prepared? && NativeMailDelivery.requested?(mail)
      @delivery_writer ||= NativeMailDelivery.new(@db, @engine)
      @delivery_writer.save(mail, ids: ids, expires: expires, issue: issue, store: @store)
    end

    def recover_mail_delivery(mail, ids:, adapter:, issue:, cutoff:)
      @delivery_reader&.recover(@reader, mail, ids: ids, adapter: adapter, issue: issue, cutoff: cutoff)
    end

    def unresolved_delivery_metadata = @delivery_reader&.unresolved.to_i

    def save_mail_subject(mail, ids:, expires:)
      return false unless prepared? && MessageSubject.valid?(mail["subject"]) &&
        MessageSubject.present?(mail["subject"]) && mail["subject"] != "Conversation"
      @subject_identity ||= NativeMailIdentity.new(@db, @engine)
      binding = @subject_identity.capture(mail, ids: ids, expected_subject: "Conversation")
      return false unless binding
      raise Invalid, "Invalid private subject deadline" unless mail.fetch("imported_until", expires) == expires &&
        expires > mail.fetch("time") && expires <= Time.now.to_i + 180 * 86_400
      @subject_origin ||= SecureRandom.hex(16)
      row = { "kind" => "mail_subject", "table" => HistoryRecord.mail_subject_table(@engine), "id" => binding["ids"].first,
        "member" => mail.fetch("sender"), "time" => mail.fetch("time"), "expires" => expires,
        "data" => { "subject" => mail.fetch("subject"), "binding" => JSON.generate(binding) } }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @subject_origin))
      true
    end

    # Native read/folder changes and deletions can narrow the audience. Never
    # reconstruct a missing copy or replace a subject changed on the destination.
    def recover_mail_subject(mail, ids:)
      sequence = @subject_sequences[ids.first]
      return unless sequence && mail["subject"] == "Conversation" && ids.all? { |id| @subject_sequences[id] == sequence }
      row = @reader.mail_subject(sequence)
      binding = HistoryRecord.mail_subject_binding(row)
      @subject_identity ||= NativeMailIdentity.new(@db, @engine)
      return unless @subject_identity.matches?(binding, mail, ids: ids)
      binding.fetch("ids").each { |id| @subject_sequences.delete(id) }
      @unresolved_subjects -= 1
      # Carry an elapsed deadline too, so another import cannot reset it.
      subject = row.dig("data", "subject") unless HistoryRecord.expired?(row, @history_cutoff)
      [subject, row.fetch("expires")]
    end

    attr_reader :unresolved_subjects

    # Reuse the same database snapshot to stream large custom values.
    # No plaintext spool file and no unbounded collection of profile text.
    def profiles = @has_profiles ? records("profile_archive") : []
    def undeliverable_mail = @has_undeliverable_mail ? records(NativeUndeliverableMail::KIND) : []
    def group_mail = @has_group_mail ? records("group_mail") : []

    def post_files = @has_post_files ? records(ProtectedPostFile::HEAD, ProtectedPostFile::PART) : []

    def mail_files = @has_mail_files ? records(ProtectedMailFile::HEAD, ProtectedMailFile::PART) : []

    def records(*kinds)
      Enumerator.new do |out|
        NativeHistoryStore.new(@db, @engine, @package.history_key).read do |row|
          out << row if kinds.include?(row["kind"])
        end
      end
    end

    def save_profile(member, owner:, original:, baseline:)
      save_member_archive("profile_archive", member, owner: owner, original: original, baseline: baseline)
    end

    def save_mail_draft_deadline(id:, owner:, time:, cutoff:, account:, draft:)
      raise Invalid, "Prepare history to keep draft deadlines" unless prepared?
      @draft_deadline_origin ||= SecureRandom.hex(16)
      row = { "kind" => NativeMailDraftDeadline::KIND, "table" => NativeMailDraftDeadline::TABLE,
        "id" => id, "member" => owner, "time" => time,
        "data" => { "cutoff" => cutoff, "owner" => account, "draft" => draft } }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @draft_deadline_origin))
    end

    def save_draft(**attributes)
      raise Invalid, "Prepare history to keep drafts" unless prepared?
      @draft_origin ||= SecureRandom.hex(16)
      ProtectedDraft.each_record(engine: @engine, origin: @draft_origin, **attributes) { |row| @store.append(row) }
    end

    # Read each kind in dependency order. A retained file must reach a
    # verified original draft, even when it came before it in the package.
    def draft_records?(type) = @draft_ranges[DRAFT_KINDS.fetch(type).first].any?

    def each_draft(type, &block)
      return enum_for(__method__, type) unless block
      kinds = DRAFT_KINDS.fetch(type)
      ranges = @draft_ranges[kinds.first]
      @reader.drafts(ranges, kinds, &block) if ranges.any?
    end

    def save_file_details(id, post, data)
      raise Invalid, "Prepare protected history before saving file details" unless prepared?
      @file_details_origin ||= SecureRandom.hex(16)
      row = { "kind" => NativeFileDetails::KIND, "table" => "attachments", "id" => id, "post" => post, "time" => 0, "data" => data }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @file_details_origin))
    end

    def file_details(sequence) = @reader.file_details(sequence)

    def save_post_file(file, **attributes)
      @post_file_origin ||= SecureRandom.hex(16)
      ProtectedPostFile.each_record(file, **attributes, engine: @engine, origin: @post_file_origin) do |row|
        @store.append(row)
      end
    end

    def save_image_original(**attributes)
      @image_origin ||= SecureRandom.hex(16)
      ProtectedImage.each_record(**attributes, engine: @engine, origin: @image_origin) { |row| @store.append(row) }
    end

    def image_records(first, parts) = @reader.image_records(first, parts)

    attr_reader :mail_origin

    def save_mail_file(file, bytes:, binding:, sender:, expires:)
      @file_origin ||= SecureRandom.hex(16)
      ProtectedMailFile.each_record(file, bytes: bytes, binding: binding, engine: @engine,
        origin: @file_origin, sender: sender, expires: expires) { |row| @store.append(row) }
    end

    def save_undeliverable_mail(mail, signature:)
      @mail_origin ||= SecureRandom.hex(16)
      row = { "kind" => NativeUndeliverableMail::KIND, "table" => mail.fetch("type"), "id" => mail.fetch("id"),
        "member" => mail.fetch("sender"), "time" => mail.fetch("time"), "expires" => mail.fetch("imported_until"),
        "data" => { "participants" => signature, "original" => JSON.generate(mail) } }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @mail_origin))
    end

    def save_group_mail(mail, signature:)
      @mail_origin ||= SecureRandom.hex(16)
      @store.append(NativeGroupMail.record(mail, engine: @engine, origin: @mail_origin, signature: signature))
    end

    def save_folder(member, owner:, original:, baseline:)
      save_member_archive("mail_folder", member, owner: owner, original: original, baseline: baseline)
    end

    def save_preference(member, owner:, original:, target:, author:)
      save_member_archive("private_preference", member, owner: owner, original: original, target: target, author: author)
    end

    def save_fallback_poll(topic, poll, ballots, signature)
      @poll_fallback.save(@store, topic, poll, ballots, signature)
    end

    def recover_polls(metadata, **options)
      @poll_fallback.recover(@reader, @package, metadata, **options)
    end

    def save_poll_guest_count(topic, guest_voters:, signature:)
      @poll_origin ||= SecureRandom.hex(16)
      row = { "kind" => NativePollMetadata::KIND, "table" => NativePollMetadata::TABLE,
        "id" => topic, "topic" => topic, "time" => Time.now.to_i,
        "data" => { "signature" => signature, "guest_voters" => guest_voters } }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @poll_origin))
    end

    def save_discussion_link(kind, id, data)
      @links_origin ||= SecureRandom.hex(16)
      @link_index = @link_index.to_i + 1
      row = { "kind" => "discussion_link", "table" => "discussion_links", "id" => @link_index,
        "time" => Time.now.to_i, kind => id, "data" => data }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @links_origin))
    end

    def catalog_hashes(codec)
      @catalogs[codec]&.hashes || {}
    end

    def index_catalog_row(row)
      codec = HistoryRecord::CATALOGS.fetch(row["kind"])
      raise Invalid, "Mismatched #{codec.label} archive profile" unless row["engine"] == @engine
      index = @catalogs[codec] ||= CatalogIndex.new(codec)
      index.add(codec.read(row))
    end
    private :index_catalog_row

    def each_catalog_row(codec)
      return enum_for(__method__, codec) unless block_given?
      records(codec.kind).each { |fields| yield codec.read(fields) }
    end

    def save_catalog_row(codec, row)
      raise Invalid, "Prepare protected history before retaining #{codec.label}" unless prepared?
      @catalog_origin ||= SecureRandom.hex(16)
      @catalog_numbers[codec] += 1
      @store.append(codec.build(row, engine: @engine, origin: @catalog_origin, index: @catalog_numbers.fetch(codec)))
    end

    def forum_rules? = !!@has_forum_rules

    def each_forum_rule
      return enum_for(__method__) unless block_given?
      return unless forum_rules?

      records("forum_rule_original").each do |fields|
        yield ProtectedForumRule.read(fields), fields.dig("data", "signature")
      end
    end

    def save_forum_rule(row:, signature:)
      raise Invalid, "Prepare history before moving forum rules" unless prepared?
      @rules_origin ||= SecureRandom.hex(16)
      @rule_number = @rule_number.to_i + 1
      @store.append(ProtectedForumRule.build(row, engine: @engine, signature: signature,
        origin: @rules_origin, index: @rule_number))
    end

    def rank_records = @has_ranks ? records("rank_original") : []

    def save_rank(id, data, member: nil)
      @rank_origin ||= SecureRandom.hex(16)
      row = { "kind" => "rank_original", "table" => "rank_titles", "id" => id,
        "time" => Time.now.to_i, "data" => data }
      row["member"] = member if member
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @rank_origin))
    end

    def icon_pairs = @has_icon_pairs ? records("smf_icon_pair") : []

    def save_icon_pair(post, topic, data)
      @artwork_origin ||= SecureRandom.hex(16)
      row = { "kind" => "smf_icon_pair", "table" => "messages", "id" => post, "topic" => topic,
        "post" => post, "time" => Time.now.to_i, "data" => data }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @artwork_origin))
    end

    def artwork_records = @has_artwork ? records("artwork_original") : []

    def save_artwork(id, data)
      @artwork_origin ||= SecureRandom.hex(16)
      row = { "kind" => "artwork_original", "table" => "artwork", "id" => id,
        "time" => Time.now.to_i, "data" => data }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @artwork_origin))
    end

    def save_site_settings(original:, written:)
      raise Invalid, "Destination already has protected board settings" if @has_site_settings
      row = { "kind" => "site_settings", "table" => "board_settings", "id" => 1,
        "time" => Time.now.to_i, "data" => { "original" => original, "written" => written } }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: SecureRandom.hex(16)))
      @has_site_settings = true
    end

    def save_display(member, **metadata)
      @display_origin ||= SecureRandom.hex(16)
      row = { "kind" => "member_display", "table" => "member_display", "id" => member,
        "time" => Time.now.to_i, "member" => member, "data" => metadata.transform_keys(&:to_s) }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @display_origin))
    end

    def inbox_records = @has_inbox_records ? records("inbox_original") : []

    def save_inbox_record(row)
      remember_inbox_record(row)
      @store.append(row)
    end

    def save_contact(member, peer, **metadata)
      @contact_origin ||= SecureRandom.hex(16)
      @contact_index = @contact_index.to_i + 1
      row = { "kind" => "member_contact", "table" => "member_contacts", "id" => @contact_index,
        "time" => Time.now.to_i, "member" => member, "data" => metadata.transform_keys(&:to_s).merge("peer" => peer) }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @contact_origin))
    end

    def save_post_like(post, member, time, data)
      raise Invalid, "Prepare protected history before retaining post thanks" unless prepared?
      @post_like_origin ||= SecureRandom.hex(16)
      @post_like_index = @post_like_index.to_i + 1
      row = { "kind" => PostLikes::KIND, "table" => PostLikeTransfer::TABLE, "id" => @post_like_index,
        "post" => post, "member" => member, "time" => time, "data" => data }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @post_like_origin))
    end

    def save_post_control(post, data)
      raise Invalid, "Prepare protected history before retaining post controls" unless prepared?
      @post_control_origin ||= SecureRandom.hex(16)
      row = { "kind" => PostControls::KIND, "table" => PostControlTransfer::TABLE, "id" => post, "post" => post,
        "time" => 0, "data" => data }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @post_control_origin))
    end

    def save_post_format(post, data)
      raise Invalid, "Prepare protected history before retaining post formats" unless prepared?
      @post_format_origin ||= SecureRandom.hex(16)
      row = { "kind" => NativePostFormats::KIND, "table" => NativePostFormats::TABLE, "id" => post, "post" => post,
        "time" => 0, "data" => data }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @post_format_origin))
    end

    def save_location(post, image, **metadata)
      @layout_origin ||= SecureRandom.hex(16)
      row = { "kind" => "photo_location", "table" => "attachments", "id" => image,
        "time" => Time.now.to_i, "post" => post, "data" => metadata.transform_keys(&:to_s).merge("image" => image) }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @layout_origin))
    end

    def save_quote(post, **metadata)
      @quote_origin ||= SecureRandom.hex(16)
      @quote_index = @quote_index.to_i + 1
      row = { "kind" => "quote_location", "table" => "post_citations", "id" => @quote_index,
        "time" => Time.now.to_i, "post" => post, "data" => metadata.transform_keys(&:to_s) }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @quote_origin))
    end

    def finish
      @smf_details_writer&.finish
      @topic_ratings_writer&.finish
      @store&.finish
    end

    def note_restorations = @member_notes.restorations

    def rating_restoration
      return unless @engine == "mybb18" && BoardMove.restore_topic_ratings?
      @topic_ratings_writer&.restoration || NativeTopicRatings::COUNTS.to_h { |key| [key, 0] }
    end

    def approval_input
      base = @store&.approval_input
      notes = @member_notes.approval_input
      base = [base, notes] if notes
      base = [base, @smf_details_writer.approval_input] if @smf_details_writer
      if @topic_ratings_writer || BoardMove.restore_topic_ratings?
        base = [base, BoardMove.restore_topic_ratings?, @topic_ratings_writer&.approval_input]
      end
      base
    end

    private

    def remember_inbox_record(row)
      @inbox_keys ||= Set.new
      unless row["engine"] == @engine && @inbox_keys.add?(row.values_at("origin", "id"))
        raise Invalid, "Duplicate or mismatched private inbox record"
      end
    end

    def save_member_archive(kind, member, **metadata)
      @member_origin ||= SecureRandom.hex(16)
      @member_index = @member_index.to_i + 1
      row = { "kind" => kind, "table" => kind, "id" => @member_index, "time" => Time.now.to_i,
        "member" => member, "data" => metadata.transform_keys(&:to_s) }
      @store.append(HistoryRecord.build(row, engine: @engine, origin: @member_origin))
    end

    def retained_links(row, links)
      HistoryRecord.remap(row) { |key, id| id if links.fetch(key).include?(id) }
    end

    def adapter
      case @engine
      when "smf20", "smf21"
        require_relative "smf_history"
        SmfHistory.new(@db, @engine)
      when "mybb18"
        require_relative "mybb_history"
        MybbHistory.new(@db, @engine)
      else
        require_relative "phpbb_history"
        PhpbbHistory.new(@db, @engine)
      end
    end
  end
end
