require_relative "../message_subject"
require_relative "../historical_poll_format"
require_relative "native_edit_target"
require_relative "mail_item"
require_relative "mail_file"
require_relative "native_draft_links"
require_relative "native_post_drafts"
require_relative "profile_record"
require_relative "native_history"
require_relative "native_signature_archive"
require_relative "native_member_evidence"
require_relative "native_inline_photos"
require_relative "native_post_formats"
require_relative "native_citations"
require_relative "native_display"
require_relative "native_site_settings"
require_relative "native_discussion_links"
require_relative "native_private_preferences"
require_relative "native_message_policy"
require_relative "native_contact_transfer"
require_relative "native_inbox_records"
require_relative "native_mail_folders"
require_relative "native_mail_file_archive"
require_relative "native_image_archive"
require_relative "native_post_file_archive"
require_relative "native_artwork"
require_relative "native_ranks"
require_relative "native_forum_rules"
require_relative "native_help"
require_relative "native_calendar"
require_relative "native_activity"
require_relative "native_smiley_catalog"
require_relative "native_reason"
require_relative "native_notice"
require_relative "phpbb_participation"

module BoardMove
  class NativeTarget < BoardTransfer::Target
    attr_reader :package, :accounts, :forums, :topics, :posts, :issues, :participation

    def initialize(db, engine)
      raise Invalid, "Unsupported private profile" unless ENGINES.include?(engine)
      super(db, engine, {})
      @undeliverable = NativeUndeliverableMail.new(db, engine, issue: method(:record_issue))
    end

    def write(directory, apply: nil)
      @package = Package.new(directory)
      @media = NativeMedia.new(@db, @engine)
      @access = NativeAccessTarget.new(@db, @engine)
      @preserve_access = BoardMove.preserve_access?
      @issues, @topics, @posts, @photo_owners = [], {}, {}, {}
      @db.require_transactional!(additional_tables)
      super(package.discussions, apply: apply)
      committed = !apply.nil?
      package.counts
    ensure
      @media&.rollback unless committed
    end

    def group_ids = @access.groups

    def archived_access_counts
      return unless @preserve_access
      package.counts.slice(*AccessRecord::KINDS).sort.to_h
    end

    # Only explicitly requested native writes appear here. An archival copy
    # alone gives no indication that anything was added to the live tables.
    def restorations
      { watches: @watches.counts, notices: @notices.restoration, activity: @activity.restoration,
        holidays: @calendar.restoration, help: @help.restoration, topic_ratings: @history.rating_restoration }.compact.merge(@history.note_restorations)
    end

    private

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")

    # Apply the inbox switch after writing individual blocks. A phpBB foe
    # only hides posts, so using one for a message block would reopen mail.
    def write_mail_preferences(preferences)
      policy = NativeMessagePolicy.new(@db, @engine)
      @mail_preferences.each do |id, allowed|
        if allowed && phpbb? && preferences.blocked_senders?(id)
          allowed = false
          record_issue("message_policy", id, "phpBB cannot enforce individual message blocks. Inbox closed for review")
        end
        report = ->(kind, _, reason) { record_issue(kind, id, reason) }
        policy.write(member: accounts.ids.fetch(id), allowed: allowed, issue: report)
      end
    end

    def additional_tables
      if phpbb?
        %w[users poll_options topics_watch bookmarks privmsgs privmsgs_to]
      elsif smf?
        %w[categories members polls poll_choices log_notify personal_messages pm_recipients]
      else
        %w[users polls threadsubscriptions privatemessages]
      end
    end

    def before_start
      @access.verify_destination!
      @notices = NativeNotice.new(@db, @engine, issue: method(:record_issue))
      @reasons = NativeReason.new(@db, @engine, issue: method(:record_issue))
      @activity = NativeActivity.new(@db, @engine, issue: method(:record_issue))
      @smiley_catalog = NativeSmileyCatalog.new(@db, @engine, issue: method(:record_issue))
      @calendar = NativeCalendar.new(@db, @engine, issue: method(:record_issue))
      @help = NativeHelp.new(@db, @engine, issue: method(:record_issue))
      @forum_rules = NativeForumRules.new(@db, @engine, issue: method(:record_issue))
      @ranks = NativeRanks.new(@db, @engine, issue: method(:record_issue))
      @artwork = NativeArtwork.new(@db, @engine, @media, issue: method(:record_issue))
      @file_details = NativeFileDetails.new(@db, @engine, mode: :write, issue: method(:record_issue))
      @post_files = NativePostFileArchive.new(@db, @engine, issue: method(:record_issue))
      @originals = NativeImageArchive::Writer.new(@db, @engine, issue: method(:record_issue))
      @file_archive = NativeMailFileArchive::Writer.new(@db, @engine, issue: method(:record_issue))
      @group_mail = NativeGroupMail.new(@db, @engine, issue: method(:record_issue))
      @folders = NativeMailFolders.new(@db, @engine, issue: method(:record_issue))
      @contacts = NativeContactTransfer.new(@db, @engine, issue: method(:record_issue))
      @watches = WatchHistory::Restore.new(@db, @engine)
      @private_preferences = NativePrivatePreferences.new(@db, @engine, issue: method(:record_issue))
      @addresses = NativeDiscussionLinks.new(@db, @engine, issue: method(:record_issue))
      @site = NativeSiteSettings.new(@db, @engine, issue: method(:record_issue))
      @display = NativeDisplay.new(@db, @engine, issue: method(:record_issue))
      @profile_writer = ProfileRecord::Writer.new(@db, @engine, issue: method(:record_issue))
      @edit_target = NativeEditTarget.new(@db, @engine)
      @topic_parents = {}
      @photos = NativeInlinePhotos.new(@db, @engine, package, issue: method(:record_issue))
      @post_likes = PostLikeTransfer.new(@db, @engine, issue: method(:record_issue))
      @post_controls = PostControlTransfer.new(@db, @engine, issue: method(:record_issue))
      @post_formats = NativePostFormats.new(@db, @engine, issue: method(:record_issue))
      @citations = NativeCitations.new(@db, @engine, package, issue: method(:record_issue))
      @preserve_drafts = BoardMove.preserve_drafts?
      @post_drafts = NativePostDrafts.new(@db, @engine, issue: method(:record_issue))
      @draft_links = NativeDraftLinks.new(@db, @engine, issue: method(:record_issue))
      direct_ids = Set.new
      @letters = Set.new
      @mail_files = {}
      @file_targets = {}
      names = {}
      reader = BoardTransfer::Reader.new(package.discussions)
      reader.each do |row|
        raise Invalid, "Export a private RubyBoard move first" unless reader.engine == "rubyboard"
        names[row["id"]] = row["name"] if row["type"] == "forum"
        @post_formats.inspect_source(row)
      end
      tree = NativeTree.new(@db, @engine)
      has_poll_ballots = false
      original_details = false
      has_poll_metadata = false
      required = Set.new
      first_guest = nil
      registered_members = false
      package.each do |row|
        @watches.observe(row)
        if row["type"] == "member"
          registered_members ||= row["status"] != "guest"
          if row["status"] == "guest" && row["signature"].to_s.empty? && row["email"].to_s.empty?
            first_guest ||= row["id"]
          else
            required << row["id"]
          end
        end
        %w[member peer sender recipient].each { |key| required << row[key] if row[key] }
        case row["type"]
        when "message"
          MailItem.validate!(MailItem.expand(row))
          raise Invalid, "Duplicate direct message" unless direct_ids.add?(row.fetch("id"))
        when "mail_item"
          MailItem.validate!(row)
          raise Invalid, "Duplicate letter" unless @letters.add?(row.fetch("id"))
          row.fetch("recipients").each { |copy| required << copy.fetch("member") }
        when "follow", "preference", "saved_search" then @private_preferences.add(row)
        when *DiscussionLink::KINDS then @addresses.add(row)
        when "site_settings" then @site.add(row)
        when "mail_folder" then @folders.add(row)
        when "contact" then @contacts.add(row)
        when "inline_photo" then @photos.layout.add(row)
        when "quote_ref" then @citations.layout.add(row)
        when "draft", "draft_file" then @post_drafts.register(row)
        when "mail_draft" then @draft_links.prepare(row, required)
        when "mail_file"
          MailFile.validate!(row)
          raise Invalid, "Duplicate private file" if @mail_files.key?(row["id"])
          @mail_files[row["id"]] = row.fetch("mail")
        when "section", "branch" then tree.add(row)
        when "poll" then has_poll_metadata = true
        when "poll_ballot" then has_poll_ballots = true
        when *AccessRecord::KINDS
          @access.add(row)
          @group_mail.remember(row) if row["type"] == "access_group"
        when "issue" then @issues << row.slice("kind", "id", "reason")
        when "edit" then @edit_target.add(row)
        when "image", "attachment"
          original_details ||= row.key?("source_file")
          @photo_owners[row.fetch("post")] = nil
        end
      end
      raise Invalid, "Discussions changed" unless reader.digest == package.discussion_digest
      @file_parents = @mail_files.values.to_set
      raise Invalid, "Missing private file parent" unless @file_parents.subset?(@letters)
      @history = NativeHistory.new(@db, @engine, @package)
      protected_images = @originals.enabled? && (package.counts["image"].positive? || package.counts["avatar"].positive?)
      protected_files = (@file_archive.enabled? && @mail_files.any?) ||
        (@post_files.enabled? && (package.counts["attachment"].positive? || original_details))
      extra_data = registered_members || package.counts["post_like"].positive? || package.counts["post_control"].positive? || direct_ids.any? || @letters.any? || has_poll_metadata || @post_formats.needed? ||
        package.counts["rank"].positive? || package.counts["artwork"].positive? || protected_files || @group_mail.enabled? || @folders.any? || @addresses.any? || @private_preferences.any? ||
        package.counts["profile"].positive? || package.counts["profile_archive"].positive? || (smf? && !@photos.layout.empty?) || !@citations.layout.empty? ||
        package.counts["display"].positive? || package.counts["contact"].positive? || package.counts["site_settings"].positive?
      save_extra = extra_data && ENV.key?("HISTORY_KEY_FILE") && @db.table_names.include?(NativeHistoryStore::TABLE)
      draft_types = %w[draft draft_file]
      draft_types << "mail_draft" if BoardMove.draft_history?(@engine)
      draft_archive = @preserve_drafts && (draft_types.any? { |kind| package.counts[kind].positive? } || @draft_links.deadline_metadata?)
      mail_archive = @undeliverable.enabled? && (direct_ids.any? || @letters.any?)
      if %w[inbox_record notice_record reason_record activity_record smiley_record calendar_record help_record forum_rule history].any? { |kind| package.counts[kind].positive? } ||
          @preserve_access || protected_files || protected_images || draft_archive || mail_archive || save_extra
        @history.prepare
      end
      @db.require_transactional!(@access.tables)
      @db.require_transactional!([poll_voter_table]) if has_poll_ballots && @db.table_names.include?(poll_voter_table)
      @mail_preferences = {}
      @accounts = NativeAccounts.new(@db, @engine, package.approval)
      archive = NativeSignatureArchive.new(@db, @engine, @history, issue: method(:record_issue))
      # Guest posts already use the native anonymous author. A shadow
      # account per post would multiply on every trip through RubyBoard.
      # Keep one disabled replay marker on a completely guest-only board.
      required << first_guest if required.empty? && first_guest
      package.each do |row|
        next unless row["type"] == "member"
        if row["status"] == "guest" && !required.include?(row["id"])
          accounts.register_guest(row.fetch("id"))
        else
          accounts.add(row) { |id, stored, reason| archive.stage(row, id, stored, reason) }
          @mail_preferences[row.fetch("id")] = BoardMove.receive_private_messages?(row)
        end
      end
      archive.flush
      @issues.concat(accounts.issues)
      # Board-relative clocks must use the final site timezone.
      @site.apply(@history)
      @display.apply(package, accounts: accounts, history: @history)
      @forums = tree.create(names)
      @access.protected_forums = tree.protected_forums
      @remaining = forums.dup
    end

    def approval_input(reader)
      raise Invalid, "Discussions changed" unless reader.digest == package.discussion_digest
      # A rehearsal that lost fewer records must not authorize a changed
      # result, for example when mail expired or a native field changed.
      review = Digest::SHA256.new
      issues.each { |issue| review.update(JSON.generate(issue.values_at("kind", "id", "reason"))) }
      super + [package.approval, participation, @notices.approval_input, @reasons.approval_input, @activity.approval_input, @smiley_catalog.approval_input, @calendar.approval_input, @help.approval_input,
        @forum_rules.approval_input, @ranks.approval_input, @artwork.approval_input, @media.identity, accounts.aliases.sort, @access.aliases.sort,
        @profile_writer.approval_input, @display.approval_input, @contacts.approval_input, @folders.approval_input, @group_mail.enabled?, @undeliverable.enabled?, @file_archive.enabled?,
        @site.approval_input, @history.approval_input, @watches.approval_input, @preserve_access, @originals.enabled?, @post_files.enabled?,
        @preserve_drafts, @post_drafts.approval_input, @draft_links.deadline_approval_input, BoardMove.restore_mail_smileys?, BoardMove.restore_mail_receipts?, @mail_deadline_decisions.hexdigest, @mail_filing_decisions.hexdigest, @mail_delivery_decisions.hexdigest, @post_formats.approval_input, @post_controls.approval_input, @post_likes.approval_input, @mail_threads.approval_input, review.hexdigest]
    end

    def add_post(row)
      row["body"] = BoardTransfer.original_body(row)
      @photos.check_literal(row["body"])
      first = @topic_posts.nil?
      old_topic = @topic.fetch("id")
      raise Invalid, "Repeated topic" if first && @topics.key?(old_topic)
      raise Invalid, "Repeated post" if @posts.key?(row["id"])
      row["name"] = accounts.aliases.fetch(row["author"], row["name"]) unless accounts.guest?(row)
      super
      id = row.fetch("native_id")
      member = accounts.author(row)
      if phpbb?
        @db.update("posts", "post_id", id, poster_id: member, post_username: "") if member != 1
      elsif smf?
        @db.update("messages", "id_msg", id, id_member: member)
      else
        @db.update("posts", "pid", id, uid: member)
      end
      @topic_parents[old_topic] = @forum
      @topics[old_topic] = @topic_id
      @posts[row["id"]] = id
      if @photo_owners.key?(row["id"])
        @photo_owners[row["id"]] = { member_id: member, post_id: id, topic_id: @topic_id, forum_id: @forum }
      end
      unless accounts.guest?(row)
        counted = @post_controls.counted?(package.post_controls.flags(row.fetch("id")))
        accounts.published(row, first: first, counted: counted)
      end
    end

    def finish_topic
      return unless @topic
      first, last = accounts.author(@first), accounts.author(@last)
      if phpbb?
        @db.update("topics", "topic_id", @topic_id, topic_poster: first)
      elsif smf?
        @db.update("topics", "id_topic", @topic_id, id_member_started: first, id_member_updated: last)
      else
        @db.update("threads", "tid", @topic_id, uid: first, lastposteruid: last)
      end
      super
      @db.update("topics", "topic_id", @topic_id, topic_last_poster_id: last) if phpbb?
    end

    def finish_forum
      super
      return unless @latest
      author = accounts.author(@latest)
      @db.update("forums", @key, @forum, forum_last_poster_id: author) if phpbb?
      @db.update("forums", @key, @forum, lastposteruid: author) if @engine == "mybb18"
    end

    def after_finish
      NativeTopicRatings.new(@db, @engine).reject_orphan_votes!(topics.values) if @engine == "mybb18"
      if phpbb?
        @participation = PhpbbParticipation.new(@db).rebuild(topic_ids: topics.values,
          user_ids: accounts.ids.values, post_count: posts.size)
      end
      @edit_target.apply!(posts: posts, accounts: accounts, issues: issues)
      @inbox = Hash.new(0)
      @sent = Hash.new(0)
      @unread = Hash.new(0)
      @missing_mail_deadlines = 0
      @mail_deadline_decisions = Digest::SHA256.new
      @mail_filing_decisions = Digest::SHA256.new
      @mail_delivery_decisions = Digest::SHA256.new
      @mail_copy_metadata = {}
      @mail_threads = NativeMailThreads::Writer.new(@db, @engine, package.mail_threads, @history, issue: method(:record_issue))
      accounts.recount
      @access.archive!(@history) if @preserve_access
      @access.apply!(members: accounts.ids, forums: forums, issues: issues)
      @post_files.prime(@photo_owners.values.filter_map { |owner| owner&.fetch(:post_id) }) if @post_files.enabled?
      preferences = NativePreferences.new(@db, @engine, watches: @watches)
      @native_polls = {}
      @poll_metadata = NativePollMetadata.new(@db, @engine, issue: method(:record_issue))
      # Capture the disabled account after the destination has set its groups.
      evidence = NativeMemberEvidence.new(@db, @engine, @history, issue: method(:record_issue))
      poll_ballots = Hash.new { |hash, key| hash[key] = [] }
      package.each do |row|
        case row["type"]
        when "member"
          next if row["status"] == "guest"
          source = row.fetch("id")
          evidence.stage(row, accounts.ids.fetch(source), accounts.placeholder(source), aliased: accounts.aliases.key?(source))
        when "history"
          @history.write(row.fetch("record"), accounts: accounts, forums: forums, topics: topics, posts: posts,
            issue: method(:record_issue))
        when "profile", "profile_archive" then @profile_writer.apply(row, accounts, history: @history)
        when "draft"
          @post_drafts.write(row, accounts: accounts, topics: topics, forums: forums, parents: @topic_parents, history: @history)
        when "preference"
          next if inactive_watch?(row)
          preferences.apply(row, members: accounts.ids, forums: forums, topics: topics, posts: posts, issues: issues)
        when "poll" then poll(row)
        when "poll_ballot" then poll_ballots[row["topic"]] << row
        when "message", "mail_item" then message(row) unless @mail_threads.child?(row)
        when "follow" then follow(row) unless inactive_watch?(row)
        when "image"
          bytes = package.bytes(row)
          owner = @photo_owners.fetch(row.fetch("post"))
          @media.add(@file_details.native_upload(row), bytes, **owner) do |native_id, digest, caption|
            @file_details.save(@history, row, id: native_id, post: owner.fetch(:post_id), rendered: digest)
            @photos.written_image(row.fetch("post"), row.fetch("id"), native_id, digest)
            @originals.save(@history, kind: "image", id: native_id, owner: owner.fetch(:post_id), bytes: bytes,
              rendered: digest, caption: row.fetch("alt"), rendered_caption: caption)
          end
        when "attachment"
          owner = @photo_owners.fetch(row.fetch("post"))
          bytes = package.bytes(row)
          warnings = @media.add(@file_details.native_upload(row), bytes, **owner) do |native_id|
            if native_id
              @file_details.save(@history, row, id: native_id, post: owner.fetch(:post_id), rendered: row.fetch("file"))
            else
              @post_files.save(@history, row, bytes, owner.fetch(:post_id))
            end
          end
          @issues.concat(warnings)
        when "avatar"
          bytes = package.bytes(row)
          @media.add(row, bytes, member_id: accounts.ids.fetch(row.fetch("member")),
            post_id: nil, topic_id: nil, forum_id: nil) do |id, digest|
            @originals.save(@history, kind: "avatar", id: id, owner: id, bytes: bytes, rendered: digest)
          end
        end
      end
      # A child can precede its root in the package. Deliver the roots
      # first so native thread IDs are known when a reply is inserted.
      if package.mail_threads.any?
        package.each { |row| message(row) if @mail_threads.child?(row) }
        @mail_threads.finish
      end
      if @post_drafts.files? || @mail_files.any? || package.counts["mail_draft"].positive?
        package.each do |row|
          case row["type"]
          when "mail_draft"
            owner = @draft_links.write(row, accounts, history: @history)
            @sent[owner] += 0 if owner && @engine == "mybb18"
          when "draft_file"
            bytes = package.bytes(row)
            target = @post_drafts.file_target(row)
            installed = false
            if @engine == "mybb18" || !@post_drafts.archiving?
              installed = @media.add_draft_file(row, bytes, target, issue: method(:record_issue))
            end
            @post_drafts.keep_file(row, bytes, @history) if @post_drafts.archiving? && !installed
          when "mail_file"
            bytes = package.bytes(row)
            installed = @media.add_mail_file(row, bytes, @file_targets[row["mail"]], issue: method(:record_issue))
            @file_archive.save(@history, row, bytes) unless installed
          end
        end
      end
      @issues.concat(@media.source_file_issues)
      @photos.apply(posts, @history)
      @citations.apply(posts, @history)
      @post_formats.apply(package, posts, @history)
      @post_controls.apply(package.post_controls.records, posts, @history)
      @post_likes.apply(package.post_likes, posts, accounts.ids, @history)
      finish_poll_ballots(poll_ballots)
      preferences.finish
      evidence.flush
      write_mail_preferences(preferences)
      @private_preferences.apply(@history, accounts: accounts, topics: topics, forums: forums) if @private_preferences.any?
      @addresses.apply(@history, forums: forums, topics: topics, posts: posts) if @addresses.any?
      @watches.finish(accounts: accounts, topics: topics, issue: method(:record_issue))
      @contacts.apply(accounts, @history)
      NativeInboxRecords.new(@db, @engine, issue: method(:record_issue)).apply(package, @history, accounts)
      @folders.apply(@history, accounts: accounts) if @folders.any?
      finish_mail_copy_metadata
      @notices.apply(package, history: @history)
      @reasons.apply(package, history: @history)
      @activity.apply(package, history: @history)
      @smiley_catalog.apply(package, history: @history)
      @calendar.apply(package, history: @history)
      @help.apply(package, history: @history)
      @forum_rules.apply(package, forums: forums, history: @history)
      @ranks.apply(package, accounts: accounts, history: @history)
      @artwork.apply(package, history: @history, forums: forums, topics: topics, posts: posts)
      if @missing_mail_deadlines.positive?
        record_issue("message_deadline", 0, "#{@missing_mail_deadlines} native letters have no verified protected return deadline. Review the original private package before returning mail")
      end
      @history.finish
      recount_messages
    end

    def poll_voter_table
      phpbb? ? "poll_votes" : smf? ? "log_polls" : "pollvotes"
    end

    def poll(row)
      topic = @topics.fetch(row["topic"])
      title, labels, totals = row.fetch_values("question", "options", "counts")
      raise Invalid, "Invalid historical poll" unless HistoricalPollFormat.valid?(title, labels, totals)
      raise Invalid, "Repeated historical poll" if @native_polls.key?(row["topic"])
      @native_polls[row["topic"]] = nil
      stamp = Integer(row.fetch("time"))
      raise Invalid, "Invalid historical poll time" unless stamp.between?(0, 4_294_967_295)
      max_choices = row["max_choices"]
      guest_voters = row["guest_voters"]
      unless HistoricalPollFormat.valid_max_choices?(max_choices, labels)
        poll_issue(row["topic"], "invalid historical selection limit omitted")
        max_choices = nil
      end
      unless HistoricalPollFormat.valid_guest_voters?(guest_voters, totals)
        poll_issue(row["topic"], "invalid anonymous voter total omitted", kind: "poll_ballot")
        guest_voters = nil
      end
      encoded_title, encoded_labels = if phpbb?
        [CGI.escapeHTML(title), labels.map { |label| CGI.escapeHTML(label) }]
      elsif smf?
        [smf_body(title), labels.map { |label| smf_body(label) }]
      else
        [title, labels]
      end
      unless representable_poll?(encoded_title, encoded_labels, totals)
        if @history.prepared?
          snapshot = row.merge("max_choices" => max_choices, "guest_voters" => guest_voters, "time" => stamp)
          @native_polls[row["topic"]] = { fallback: snapshot, totals: totals }
        else
          poll_issue(row["topic"], "poll exceeds native choice, text or count limits; omitted without changing totals")
        end
        return
      end

      expired_at = [[stamp, Time.now.to_i - 60].min, 1].max
      native = if phpbb?
        @db.update("topics", "topic_id", topic, poll_title: encoded_title, poll_start: expired_at,
          poll_length: 1, poll_max_options: max_choices || 1)
        encoded_labels.each_with_index do |label, index|
          @db.insert("poll_options", topic_id: topic, poll_option_id: index + 1,
            poll_option_text: label, poll_option_total: totals[index])
        end
        topic
      elsif smf?
        id = @db.insert("polls", question: encoded_title, voting_locked: 1, expire_time: expired_at,
          hide_results: 0, change_vote: 0, guest_vote: 0, max_votes: max_choices || 1, num_guest_voters: guest_voters || 0)
        @db.update("topics", "id_topic", topic, id_poll: id)
        encoded_labels.each_with_index do |label, index|
          @db.insert("poll_choices", id_poll: id, id_choice: index + 1, label: label, votes: totals[index])
        end
        id
      else
        separator = "||~|~||"
        fields = { tid: topic, question: encoded_title, dateline: stamp, options: encoded_labels.join(separator),
          votes: totals.join(separator), numoptions: labels.size, numvotes: totals.sum, closed: 1, public: 0,
          multiple: max_choices.to_i > 1 ? 1 : 0 }
        fields[:maxoptions] = max_choices || 1 if poll_column("polls", "maxoptions")
        id = @db.insert("polls", fields)
        @db.update("threads", "tid", topic, poll: id)
        id
      end
      @native_polls[row["topic"]] = { id: native, totals: totals, guest_voters: guest_voters, max_choices: max_choices }
    end

    def representable_poll?(title, labels, totals)
      if phpbb?
        labels.size <= 127 && totals.all? { |count| count <= 16_777_215 } &&
          fits_poll_text?("topics", "poll_title", [title], 255) && fits_poll_text?("poll_options", "poll_option_text", labels, 65_535, bytes: true)
      elsif smf?
        totals.all? { |count| count <= 65_535 } && fits_poll_text?("polls", "question", [title], 255) &&
          fits_poll_text?("poll_choices", "label", labels, 255)
      else
        separator = "||~|~||"
        labels.none? { |label| label.include?(separator) } && totals.sum <= HistoricalPollFormat::MAX_COUNT &&
          fits_poll_text?("polls", "question", [title], 200) &&
          fits_poll_text?("polls", "options", [labels.join(separator)], 65_535, bytes: true) &&
          fits_poll_text?("polls", "votes", [totals.join(separator)], 65_535, bytes: true)
      end
    end

    def poll_column(table, column)
      @poll_columns ||= {}
      key = [table, column]
      return @poll_columns[key] if @poll_columns.key?(key)

      @poll_columns[key] = @db.query("SELECT CHARACTER_MAXIMUM_LENGTH, CHARACTER_SET_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND column_name='#{column}'").rows.first
    end

    def fits_poll_text?(table, column, values, practical_limit, bytes: false)
      length, charset = poll_column(table, column)
      limit = length.to_i.positive? ? [length.to_i, practical_limit].min : practical_limit
      values.all? { |value| (bytes ? value.bytesize : value.length) <= limit && native_text_representable?(value, charset) }
    end

    def poll_issue(topic, reason, kind: "poll")
      @issues << { "kind" => kind, "id" => topic, "reason" => reason }
    end

    def finish_poll_ballots(by_topic)
      @native_polls.each do |topic, record|
        next unless record
        rows = by_topic.delete(topic) || []
        ballots = HistoricalPollFormat::Ballots.new(record.fetch(:totals))
        max_choices = record[:max_choices]
        rows.each do |row|
          source_member = row["member"]
          member = if source_member.is_a?(Integer) && !accounts.guest?({ "author" => source_member })
            accounts.ids[source_member]
          end
          ballots.add(member, row["choice"])
        end
        ballots.notices.each { |notice| poll_issue(topic, notice, kind: "poll_ballot") }
        if record[:fallback]
          native_topic = @topics.fetch(topic)
          signature = @poll_metadata.fingerprint(native_topic, empty: true)
          raise Invalid, "Cannot verify an empty topic for protected poll recovery" unless signature
          votes = ballots.consistent? ? ballots.selections : []
          @history.save_fallback_poll(native_topic, record[:fallback], votes, signature)
          poll_issue(topic, "Poll exceeds native limits. Snapshot retained in protected history only")
          next
        end
        if ballots.consistent? && @db.table_names.include?(poll_voter_table)
          if max_choices && ballots.max_choices > max_choices
            poll_issue(topic, "retained selections exceed the historical selection limit; adjusted closed-poll metadata", kind: "poll_ballot")
          end
          max_choices = [max_choices.to_i, ballots.max_choices].max
          write_poll_ballots(record, ballots, max_choices)
          retained_voters = ballots.selections.map(&:first).uniq.size
        else
          poll_issue(topic, "destination voter log unavailable; option totals kept", kind: "poll_ballot") if rows.any? && !@db.table_names.include?(poll_voter_table)
          retained_voters = 0
        end
        @poll_metadata.save(@history, topic: topic, native_topic: @topics.fetch(topic), guest_voters: record[:guest_voters])
        minimum_voters = record[:totals].max
        if max_choices
          minimum_voters = [minimum_voters, (record[:totals].sum.to_f / max_choices).ceil].max
        end
        if smf? && retained_voters + record[:guest_voters].to_i < minimum_voters
          poll_issue(topic, "distinct voter total incomplete on SMF; derived percentages may differ; option totals kept", kind: "poll_ballot")
        end
      end
      by_topic.each_key { |topic| poll_issue(topic, "ballots for an unavailable poll omitted", kind: "poll_ballot") }
    end

    def write_poll_ballots(record, ballots, max_choices)
      id = record.fetch(:id)
      if phpbb?
        @db.update("topics", "topic_id", id, poll_max_options: max_choices)
        ballots.selections.each do |member, choice|
          @db.insert("poll_votes", topic_id: id, poll_option_id: choice, vote_user_id: member, vote_user_ip: "")
        end
      elsif smf?
        @db.update("polls", "id_poll", id, max_votes: max_choices)
        ballots.selections.each do |member, choice|
          @db.insert("log_polls", id_poll: id, id_member: member, id_choice: choice)
        end
      else
        fields = { multiple: max_choices > 1 ? 1 : 0, public: 0 }
        fields[:maxoptions] = max_choices if poll_column("polls", "maxoptions")
        @db.update("polls", "pid", id, fields)
        ballots.selections.each do |member, choice|
          @db.insert("pollvotes", pid: id, uid: member, voteoption: choice, dateline: 0, ipaddress: "")
        end
      end
    end

    def inactive_watch?(row)
      return false unless @private_preferences.mail_only?(row)
      record_issue(row.fetch("kind"), row.fetch("member"), "Watch left inactive because it would subscribe this member to email")
      true
    end

    def follow(row)
      id, topic = accounts.ids.fetch(row["member"]), @topics.fetch(row["topic"])
      if row.fetch("kind") == "bookmark"
        if phpbb?
          @db.insert("bookmarks", user_id: id, topic_id: topic)
        else
          @issues << { "kind" => "bookmark", "id" => row["topic"], "reason" => "no equivalent, left private" }
        end
      elsif row["kind"] != "subscription"
        raise Invalid, "Invalid follow"
      elsif phpbb?
        @db.insert("topics_watch", user_id: id, topic_id: topic, **@watches.fields("topics_watch", row))
      elsif smf?
        @db.insert("log_notify", id_member: id, id_topic: topic, id_board: 0)
      else
        @db.insert("threadsubscriptions", uid: id, tid: topic, notification: 0, **@watches.fields("threadsubscriptions", row))
      end
    end

    def recount_messages
      (@inbox.keys | @sent.keys).each do |id|
        if phpbb?
          @db.update("users", "user_id", id, user_unread_privmsg: @unread[id])
        elsif smf?
          @db.update("members", "id_member", id, instant_messages: @inbox[id], unread_messages: @unread[id])
        else
          # MyBB's unread badge counts only the real inbox. A destination
          # may have normalized a custom folder or rejected a placement.
          total, unread = @db.query(<<~SQL).rows.first
            SELECT COUNT(*), COALESCE(SUM(folder=1 AND status=0),0)
            FROM {prefix}privatemessages WHERE uid=#{Integer(id)}
          SQL
          @db.update("users", "uid", id, totalpms: total.to_i, unreadpms: unread.to_i)
        end
      end
    end

    def native_message_subject(row)
      value = row["subject"]
      return "Conversation" if value.nil? || value == ""
      if MessageSubject.valid?(value)
        return "Conversation" unless MessageSubject.present?(value)
        text = @engine == "mybb18" ? value : CGI.escapeHTML(value)
        limit, charset = message_subject_column
        return text if text.length <= limit && native_text_representable?(text, charset)
        return "Conversation"
      end
      @issues << { "kind" => "message_subject", "id" => row["id"], "reason" => "subject cannot be represented on this destination; omitted" }
      "Conversation"
    end

    def message_subject_column
      @message_subject_column ||= begin
        table, field, default_limit = if phpbb?
          ["privmsgs", "message_subject", 255]
        elsif smf?
          ["personal_messages", "subject", 255]
        else
          ["privatemessages", "subject", 120]
        end
        limit, charset = @db.query("SELECT CHARACTER_MAXIMUM_LENGTH, CHARACTER_SET_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND column_name='#{field}'").rows.first
        [[limit.to_i.positive? ? limit.to_i : default_limit, default_limit].min, charset]
      end
    end

    def native_text_representable?(text, charset)
      return true if charset.nil? || charset == "utf8mb4"
      return text.codepoints.all? { |point| point <= 0xffff } if %w[utf8 utf8mb3].include?(charset)
      return false unless charset.match?(/\A[a-zA-Z0-9_]+\z/)

      converted = @db.query("SELECT CONVERT(CONVERT(CONVERT(X'#{text.unpack1('H*')}' USING utf8mb4) USING #{charset}) USING utf8mb4)").rows.dig(0, 0)
      converted == text
    end

    # Folder definitions may also be installed after the last live letter.
    # Observe final placements, definitions and recipient action flags
    # without holding mail bodies or private names in the delivery queue.
    def finish_mail_copy_metadata
      return if @mail_copy_metadata.empty?
      package.each do |row|
        delivery = @mail_copy_metadata.delete([row["type"], row["id"]])
        next unless delivery
        ids, expires = delivery
        mail = MailItem.remap(MailItem.expand(row)) { |id| accounts.ids.fetch(id) }
        if mail.key?("groups")
          mail["groups"] = mail.fetch("groups").map { |group| { "id" => @access.groups.fetch(group.fetch("id")), "blind" => group.fetch("blind") } }
        end
        filing = @history.save_mail_filing(mail, ids: ids, expires: expires, issue: method(:record_issue))
        delivery_status = @history.save_mail_delivery(mail, ids: ids, expires: expires, issue: method(:record_issue))
        @mail_filing_decisions.update(JSON.generate([row["type"], row["id"], filing])) unless filing.empty?
        read_times = @history.save_mail_read_times(mail, ids: ids, expires: expires, issue: method(:record_issue))
        receipt = @history.save_mail_receipts(mail, ids: ids, expires: expires, issue: method(:record_issue))
        @mail_delivery_decisions.update(JSON.generate([row["type"], row["id"], delivery_status, read_times, receipt]))
      end
      raise Invalid, "Missing protected mailbox metadata source" unless @mail_copy_metadata.empty?
    end

    def record_issue(kind, id, reason)
      issues << { "kind" => kind, "id" => id, "reason" => reason }
    end

    def message(row, threads: @mail_threads)
      mail = MailItem.validate!(MailItem.expand(row))
      if mail.fetch("time") > Time.now.to_i
        record_issue(row["type"], row["id"], "future sent date")
        return
      end
      expires = mail.fetch("imported_until") { mail.fetch("time") + 180 * 86_400 }
      if !expires.is_a?(Integer) || expires <= Time.now.to_i
        record_issue(row["type"], row["id"], "message expired before import")
        return
      end
      raise Invalid, "Invalid imported expiry" if expires > Time.now.to_i + 180 * 86_400 && mail.key?("imported_until")
      mapped = MailItem.remap(mail) do |member|
        raise Invalid, "Guest message participant" if accounts.guest?("author" => member)
        accounts.ids.fetch(member)
      end
      has_files = row["type"] == "mail_item" && @file_parents.include?(row["id"])
      if mail.key?("groups")
        if !phpbb? || mail["groups"].any? { |address| address["retired"] }
          # Flattening a group to its historical deliveries exposes private
          # names to the sender. Current membership can disclose the body.
          saved = @group_mail.save(mapped, history: @history, names: @group_mail.names, expires: expires,
            files: has_files && !@file_archive.enabled?)
          threads&.archived(row, "group_mail", expires) if saved
          @file_archive.group(mapped, origin: @history.mail_origin, expires: expires) if saved && has_files
          return
        end
        if mail["sent"] && mail["groups"].any? { |group| group["name"] != @access.aliases[group["id"]] }
          record_issue("mail_header", row["id"], "phpBB uses the destination group name in sent headers; check original names in the private package")
        end
        mapped["groups"] = mail.fetch("groups").map do |group|
          id = @access.groups.fetch(group.fetch("id")) { raise Invalid, "Mail group missing from access records" }
          { "id" => id, "blind" => group.fetch("blind") }
        end
      end
      shortened = mail.key?("imported_until") && expires < mail.fetch("time") + 180 * 86_400
      if shortened && !@history.prepared?
        record_issue("message_deadline", row["id"], "Earlier source mail deadline requires prepared protected history; letter omitted")
        return
      end
      @mail_adapter ||= MailItem.adapter(@db, @engine)
      recipient_ids = {}
      if @engine == "mybb18" && @draft_links.tracking_replies?
        mail["recipients"].each_with_index do |copy, index|
          recipient_ids[mapped["recipients"][index]["member"]] = copy["member"] if copy["kept"]
        end
      end
      native_id = nil
      draft_deliveries = []
      native_subject = native_message_subject(mapped)
      archive = if @undeliverable.enabled? && !mapped.key?("groups")
        lambda do |reason|
          saved = @undeliverable.save(row, mapped, reason: reason, expires: expires, history: @history,
            files: has_files, archive: @file_archive)
          threads&.archived(row, "undeliverable_mail", expires) if saved
          saved
        end
      end
      written = @mail_adapter.write(mapped, subject: native_subject, issue: method(:record_issue), archive: archive) do |id, member|
        native_id = id
        draft_deliveries << [id, member && recipient_ids.fetch(member)] if @draft_links.tracking_replies?
        if phpbb? && has_files && mapped["sent"]
          owners = mapped.fetch("recipients").filter_map { |copy| copy["member"] if copy["kept"] }
          @file_targets[row["id"]] = { id: id, sender: mapped["sender"], recipients: owners, time: mapped["time"] }
        end
      end
      return unless written
      ids = @engine == "mybb18" ? @mail_adapter.written_ids : [native_id]
      threads&.delivered(row, mapped, native_id, @mail_adapter)
      smileys = @history.restore_mail_smileys(mapped, ids: ids)
      # Reply proofs include native parser state. Capture them only after the
      # final smiley switch and native head have been installed.
      draft_deliveries.each { |id, member| @draft_links.delivered(mail, id, member, mapped: mapped) }
      saved_deadline = @history.save_mail_deadline(mapped, ids: ids, expires: expires, restored_smileys: smileys == :enabled) do |entry|
        threads&.record(row, NativeMailThreads.reference(entry), expires)
      end
      if mapped.key?("details")
        if smileys != :unselected
          smiley_notice = case smileys
          when :enabled then "Historical smiley preference enabled on all retained native copies"
          when :disabled then "Historical disabled smiley preference retained"
          when :unknown then "No exact historical per-letter smiley preference was available"
          when :unsupported then "Native letter smiley preference unavailable for this profile"
          when :history_needed then "Prepare protected history before enabling historical letter smileys"
          else "Native letter smiley preference could not be verified. Safe defaults retained"
          end
          record_issue("mail_smileys", row["id"], smiley_notice)
        end
        reason = if saved_deadline
          smileys == :enabled ? "Original letter details retained in expiring protected history" :
            "Original letter details retained only in expiring protected history"
        else
          "Original letter details remain in the private package. Prepare protected history for return"
        end
        record_issue("mail_details", row["id"], reason)
      end
      if smileys == :enabled && !saved_deadline
        raise Invalid, "Could not bind restored letter smileys to protected history; native move rolled back"
      end
      if shortened && !saved_deadline
        raise Invalid, "Could not verify an earlier protected mail deadline; native move rolled back"
      end
      @missing_mail_deadlines ||= 0
      @missing_mail_deadlines += 1 unless saved_deadline
      (@mail_deadline_decisions ||= Digest::SHA256.new).update(JSON.generate([row["type"], row["id"], expires, saved_deadline, smileys]))
      known_times = mapped.fetch("recipients").any? { |copy| copy["read_at"] }
      has_labels = mapped["sent_labels"] || mapped.fetch("recipients").any? { |copy| copy["labels"] }
      if known_times && !@history.prepared? && !(@engine == "mybb18" && @mail_adapter.read_time_column?)
        record_issue("mail_read_time", row["id"], "Only the read flag will return. Prepare protected history to keep known read times")
      end
      unless @history.prepared?
        states = [mapped["sent_state"], *mapped["recipients"].map { |copy| copy["state"] }].compact
        lost = states.any? do |state|
          (state["important"] && !(phpbb? && @mail_adapter.important_column?)) ||
            (state["action"] && !(@engine == "mybb18" && (!state["action_at"] || @mail_adapter.action_time_column?)))
        end
        lost ||= @engine == "mybb18" && mapped["recipients"].any? { |copy| !copy["read"] && copy.dig("state", "action") }
        record_issue("mail_delivery", row["id"], "Prepare protected history to retain unsupported private copy status") if lost
      end
      if NativeMailReceipts.requested?(mapped) && !@history.prepared?
        record_issue("mail_receipt", row["id"], "Prepare protected history to retain earlier receipt statuses; no native request renewed")
      end
      if @history.prepared? && (NativeMailDelivery.requested?(mapped) || NativeMailReceipts.requested?(mapped) || has_labels || known_times)
        (@mail_copy_metadata ||= {})[[row["type"], row["id"]]] = [ids, expires]
      end
      if native_subject == "Conversation" && native_subject != mapped["subject"] &&
          MessageSubject.valid?(mapped["subject"]) && MessageSubject.present?(mapped["subject"])
        saved = @history.save_mail_subject(mapped, ids: ids, expires: expires)
        reason = saved ? "Native subject replaced with Conversation. Original retained in expiring protected history" :
          "Native subject replaced with Conversation. Original could not be retained in protected history"
        record_issue("message_subject", row["id"], reason)
      end
      if has_files && @file_archive.enabled?
        @file_archive.native(mapped, ids: ids, expires: expires)
      end

      @sent[mapped["sender"]] += 1 if mapped["sent"]
      mapped.fetch("recipients").each do |copy|
        next unless copy.fetch("kept")
        member = copy.fetch("member")
        @inbox[member] += 1
        @unread[member] += 1 unless copy.fetch("read")
      end
    end
  end
end
