require "set"
require_relative "../message_subject"
require_relative "../historical_poll_format"
require_relative "native_edit_source"
require_relative "mail_item"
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
require_relative "native_redirects"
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

module BoardMove
  class NativeSource < BoardTransfer::Source
    def read(directory)
      raise Invalid, "Unsupported private profile" unless ENGINES.include?(@engine)
      @topic_parents = {}
      @posts, @topics, @members = Set.new, Set.new, Set.new
      if BoardMove.preserve_hidden_files?
        require_relative "native_hidden_files"
        @hidden_files = NativeHiddenFiles.new(@db, @engine, issue: method(:issue))
        @hidden_parents = {}
      end
      BoardMove.preserve_drafts? if @engine == "smf20"
      @package = Package.new(directory)
      @file_details = NativeFileDetails.new(@db, @engine, mode: :read, issue: method(:issue))
      @post_files = NativePostFileArchive.new(@db, @engine, issue: method(:issue))
      @originals = NativeImageArchive::Reader.new(@db, @engine, issue: method(:issue))
      @file_archive = NativeMailFileArchive::Reader.new(@db, @engine, issue: method(:issue))
      @photos = NativeInlinePhotos.new(@db, @engine, @package, issue: method(:issue))
      @citations = NativeCitations.new(@db, @engine, @package, issue: method(:issue))
      @package.write(@engine) do
        super(@package.discussions) do
          read_global_announcements if @engine == "phpbb30"
          structure
          batches(accounts_query(ids_only: true)) { |id, *| @members << id }
          history = NativeHistory.new(@db, @engine, @package)
          history.export(members: @members, forums: @forums,
            topics: @topics, posts: @posts, issue: method(:issue), mail_files: @file_archive, images: @originals,
            post_files: @post_files, file_details: @file_details, hidden_parents: @hidden_parents)
          accounts(history)
          formats = NativePostFormats.new(@db, @engine, issue: method(:issue))
          format_proofs = formats.recover(@package, history.post_formats)
          formats.read_preferences(@package, @posts, format_proofs)
          PostControlTransfer.new(@db, @engine, issue: method(:issue)).export(@package, @posts, history.post_controls)
          PostLikeTransfer.new(@db, @engine, issue: method(:issue)).export(@package,
            posts: @posts, members: @members, saved: history.post_likes)
          NativeNotice.new(@db, @engine, issue: method(:issue)).export(@package, history: history)
          NativeReason.new(@db, @engine, issue: method(:issue)).export(@package, history: history)
          NativeActivity.new(@db, @engine, issue: method(:issue)).export(@package, history: history)
          NativeSmileyCatalog.new(@db, @engine, issue: method(:issue)).export(@package, history: history)
          NativeCalendar.new(@db, @engine, issue: method(:issue)).export(@package, history: history)
          NativeHelp.new(@db, @engine, issue: method(:issue)).export(@package, history: history)
          NativeForumRules.new(@db, @engine, issue: method(:issue)).export(@package, forums: @forums, history: history)
          NativeRanks.new(@db, @engine, issue: method(:issue)).export(@package, history: history, members: @members)
          ProfileRecord.read(@db, @engine, @package, members: @members, issue: method(:issue), saved: history.profiles)
          native_pins = public_pin_scope
          NativeRedirects.new(@db, @engine, issue: method(:issue)).export(@package, topics: @topics)
          NativeDiscussionLinks.new(@db, @engine, issue: method(:issue)).export(@package,
            saved: history.discussion_links, forums: @forums, topics: @topics, posts: @posts, native_pins: native_pins)
          NativeSiteSettings.new(@db, @engine, issue: method(:issue)).export(@package, saved: history.site_settings)
          NativeDisplay.new(@db, @engine, issue: method(:issue)).export(@package, members: @members, saved: history.displays)
          NativeContactTransfer.new(@db, @engine, issue: method(:issue)).export(@package, members: @members, saved: history.contacts)
          inbox = NativeInboxRecords.new(@db, @engine, issue: method(:issue))
          fresh = inbox.export(@package, history, members: @members)
          Inventory.native(@package, @db, inbox_captured: fresh, community_tables: history.community_tables,
            history_tables: history.alert_tables + history.staff_tables + history.smf_detail_tables + history.smf_case_tables)
          NativeMailFolders.new(@db, @engine, issue: method(:issue)).export(@package, members: @members, saved: history.folders)
          NativeEditSource.new(@db, @engine).export(@package, posts: @posts, members: @members)
          NativeAccessSource.new(@db, @engine).write(@package)
          NativePreferences.new(@db, @engine).export(@package, members: @members, forums: @forums,
            topics: @topics, posts: @posts)
          NativePrivatePreferences.new(@db, @engine, issue: method(:issue)).export(@package,
            saved: history.private_preferences, members: @members, topics: @topics, forums: @forums)
          @draft_owners = NativePostDrafts.new(@db, @engine, issue: method(:issue)).export(@package,
            members: @members, forums: @forums, topics: @topics, parents: @topic_parents, history: history)
          @poll_metadata = NativePollMetadata.new(@db, @engine, issue: method(:issue))
          @poll_guest_counts = history.poll_guest_counts
          polls
          history.recover_polls(@poll_metadata, members: @members, topics: @topics, issue: method(:issue))
          subscriptions
          messages(history)
          @photos.track_history(history.photo_locations)
          media(history)
          @file_archive.export(@package, history.mail_files, after: @last_mail_file)
          @photos.export(format_proofs: format_proofs)
          @citations.export(@posts, history.quote_locations, format_proofs: format_proofs)
          exclusions
        end
      end
    end

    private

    def post_content(id, text)
      @photos.candidate(id, text)
      @citations.candidate(id, text)
      super
    end

    def included(topic, post, forum)
      @topic_parents[topic] = forum
      @topics << topic
      @posts << post
    end

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")
    def query(sql) = @db.query(sql).rows

    def batches(sql)
      offset = 0
      loop do
        rows = query("#{sql} LIMIT 250 OFFSET #{offset}")
        rows.each { |row| yield(*row) }
        break if rows.size < 250
        offset += rows.size
      end
    end

    def issue(kind, id, reason)
      @package.add("issue", kind: kind, id: id, reason: reason)
    end

    # phpBB 3.0 stores global announcements in forum zero. Assign them
    # their own staff-only review forum outside phpBB's physical ID range.
    def read_global_announcements
      return if query(discussions(0, 0, 0)).empty?
      @global_forum = 2**32
      @writer.add("forum", id: @global_forum, name: "Global announcements")
      read_forum(@global_forum, source_id: 0)
      issue("forum", @global_forum, "Review the audience of the original global announcements before opening this forum")
    end

    def public_pin_scope
      pins = Set.new
      if phpbb?
        batches("SELECT topic_id FROM {prefix}topics WHERE topic_type=3 ORDER BY topic_id") do |id|
          next unless @topics.include?(id)
          @package.add("board_pin", topic: id)
          pins.add(id)
        end
      end
      pins
    end

    def structure
      if smf?
        sections = query("SELECT id_cat,name,cat_order FROM {prefix}categories")
        branches = query("SELECT id_board,id_parent,board_order,description,id_cat FROM {prefix}boards WHERE redirect=''")
      elsif phpbb?
        sections = query("SELECT forum_id,forum_name,left_id FROM {prefix}forums WHERE forum_type=0")
        branches = query("SELECT forum_id,parent_id,left_id,forum_desc FROM {prefix}forums WHERE forum_type=1")
      else
        sections = query("SELECT fid,name,disporder FROM {prefix}forums WHERE type='c'")
        branches = query("SELECT fid,pid,disporder,description FROM {prefix}forums WHERE type='f' AND linkto=''")
      end
      branches << [@global_forum, 0, 0, "Originally shown across the board."] if @global_forum
      sections.each { |id, name, order| @package.add("section", id: id, name: forum_text(name), position: order) }
      section_ids = sections.map(&:first).to_set
      @forums = branches.map(&:first).to_set
      parents = branches.to_h { |id, parent, *| [id, parent] }
      branches.each do |id, parent, order, description, section|
        unless smf?
          cursor = parent
          seen = Set.new
          while parents.key?(cursor)
            raise Invalid, "Circular forum hierarchy" unless seen.add?(cursor)
            cursor = parents.fetch(cursor)
          end
          section = cursor
          parent = 0 if section_ids.include?(parent)
        end
        raise Invalid, "Missing section for forum #{id}" unless section.zero? || section_ids.include?(section)
        @package.add("branch", id: id, parent: parent, position: order, section: section,
          description: (@engine == "mybb18" ? forum_text(description) : plain_text(description, "")), access: "review")
      end
    end

    def accounts_query(ids_only: false)
      id, columns, from = if phpbb?
        ["user_id", "username,user_regdate,user_sig,user_email,user_type=0,user_sig_bbcode_uid",
          "users WHERE user_id>1 AND user_type<>2"]
      elsif smf?
        ["id_member", "real_name,date_registered,signature,email_address,is_activated=1 AND id_group<>1,''", "members"]
      else
        standing = mybb_standing unless ids_only
        ["uid", "username,regdate,signature,email,#{standing},''", "users WHERE uid>0"]
      end
      "SELECT #{ids_only ? id : "#{id},#{columns}"} FROM {prefix}#{from} ORDER BY #{id}"
    end

    # MyBB cleanup clears both the posting flags and their deadlines.
    # An elapsed deadline alone cannot clear a hold. Check only integer
    # columns so that SQL never treats a malformed string as numeric zero.
    # NULL means the account needs review beyond the existing group check.
    def mybb_standing
      numeric = @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}users'
          AND data_type IN ('tinyint','smallint','mediumint','int','bigint')
      SQL
      return "NULL" unless numeric.include?("usergroup")

      controls = %w[moderateposts moderationtime suspendposting suspensiontime coppauser]
      clear = (controls - numeric).empty? ? controls.map { |field| "#{field}=0" }.join(" AND ") : "0"
      "CASE WHEN usergroup<>2 THEN 0 WHEN usergroup=2 AND #{clear} THEN 1 END"
    end

    def accounts(history)
      held = 0
      policy = NativeMessagePolicy.new(@db, @engine)
      evidence = NativeMemberEvidence.new(@db, @engine, history, issue: method(:issue))
      signatures = NativeSignatureArchive.new(@db, @engine, history, issue: method(:issue))
      enum_for(:batches, accounts_query).each_slice(250) do |page|
        ids = page.map(&:first).to_set
        signatures.page(ids)
        evidence.page(ids)
        allowed = {}
        policy.read(members: ids, issue: method(:issue)) { |id, value| allowed[id] = value }
        page.each do |id, name, time, signature, email, ordinary, uid|
          held += 1 if @engine == "mybb18" && ordinary.nil?
          @package.add("member", id: id, name: decode(name), time: time, **evidence.fields(id, email),
            receive_private_messages: allowed[id] == true, status: ordinary == 1 && !evidence.unverified?(id) ? "active" : "restricted",
            **signatures.fields(id, plain_text(signature, uid)))
        end
      end
      if held.positive?
        issue("account_standing", 0, "MyBB accounts held for review: #{held}. Check source account controls before accepting claims")
      end
    end

    def polls
      if phpbb?
        maximum = optional_poll_column("topics", "poll_max_options")
        batches("SELECT topic_id,poll_title,poll_start,#{maximum} FROM {prefix}topics WHERE poll_start>0 ORDER BY topic_id") do |id, title, time, max_choices|
          options = query("SELECT poll_option_id,poll_option_text,poll_option_total FROM {prefix}poll_options WHERE topic_id=#{Integer(id)} ORDER BY poll_option_id")
          if poll(id, title, time, options, max_choices: max_choices)
            poll_ballots(id, id, options, "poll_votes", "topic_id", "vote_user_id", "poll_option_id", guest: 1)
          end
        end
      elsif smf?
        hidden_polls = HiddenSmfPoll.new(@db, @engine, @package) if BoardMove.preserve_hidden_polls?
        maximum = optional_poll_column("polls", "max_votes", qualifier: "p.")
        guests = optional_poll_column("polls", "num_guest_voters", qualifier: "p.")
        sql = <<~SQL
          SELECT t.id_topic,p.id_poll,p.question,m.poster_time,p.hide_results,#{maximum},#{guests} FROM {prefix}topics t
          JOIN {prefix}polls p ON p.id_poll=t.id_poll JOIN {prefix}messages m ON m.id_msg=t.id_first_msg ORDER BY t.id_topic
        SQL
        batches(sql) do |id, pid, title, time, hidden, max_choices, guest_voters|
          unless hidden.zero?
            if hidden_polls && @topics.include?(id)
              hidden_polls.capture(id, pid, time)
              issue("poll", id, "Hidden results retained only in protected history")
            else
              issue("poll", id, "results hidden")
            end
            next
          end
          options = query("SELECT id_choice,label,votes FROM {prefix}poll_choices WHERE id_poll=#{Integer(pid)} ORDER BY id_choice")
          if poll(id, title, time, options, max_choices: max_choices, guest_voters: guest_voters)
            poll_ballots(id, pid, options, "log_polls", "id_poll", "id_member", "id_choice", guest: 0)
          end
        end
      else
        multiple = optional_poll_column("polls", "multiple")
        maximum = optional_poll_column("polls", "maxoptions")
        batches("SELECT pid,tid,question,dateline,options,votes,numoptions,numvotes,#{multiple},#{maximum} FROM {prefix}polls ORDER BY pid") do |pid, id, title, time, labels, totals, numoptions, numvotes, multi, max_choices|
          options = mybb_poll_options(labels, totals, numoptions, numvotes, id)
          next unless options
          max_choices = multi == 1 ? (max_choices.to_i.positive? ? max_choices : options.length) : 1
          if poll(id, title, time, options, max_choices: max_choices)
            poll_ballots(id, pid, options, "pollvotes", "pid", "uid", "voteoption", guest: 0)
          end
        end
      end
    end

    def optional_poll_column(table, column, qualifier: "")
      @poll_columns ||= {}
      names = @poll_columns[table] ||= @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.flatten
      names.include?(column) ? "#{qualifier}#{column}" : "NULL"
    end

    def mybb_poll_options(labels, totals, numoptions, numvotes, topic)
      unless labels.is_a?(String) && totals.is_a?(String)
        issue("poll", topic, "invalid native poll text or totals; omitted")
        return
      end
      labels = labels.split("||~|~||", -1)
      counts = totals.split("||~|~||", -1).map { |value| Integer(value, 10) }
      if labels.length != counts.length || labels.length != numoptions || counts.sum != numvotes
        issue("poll", topic, "inconsistent native poll totals or option count; omitted")
        return
      end
      labels.zip(counts).each_with_index.map { |(label, count), index| [index + 1, label, count] }
    rescue ArgumentError
      issue("poll", topic, "invalid native poll totals; omitted")
      nil
    end

    def poll(id, title, time, options, max_choices: nil, guest_voters: nil)
      unless @topics.include?(id)
        issue("poll", id, "topic excluded")
        return false
      end
      unless title.is_a?(String) && title.valid_encoding? && options.all? { |_, label, _| label.is_a?(String) && label.valid_encoding? }
        issue("poll", id, "invalid native poll text; omitted")
        return false
      end
      labels = options.map { |_, label, _| plain_text(label, "") }
      counts = options.map(&:last)
      title = plain_text(title, "")
      unless options.map(&:first).uniq.size == options.size && HistoricalPollFormat.valid?(title, labels, counts)
        issue("poll", id, "invalid or oversized historical poll; omitted without changing totals")
        return false
      end
      fields = { topic: id, question: title, time: time, options: labels, counts: counts }
      fields[:max_choices] = [max_choices, labels.length].min if max_choices.is_a?(Integer) && max_choices.positive?
      guest_voters = @poll_metadata.recover(id, guest_voters, counts, @poll_guest_counts.fetch(id, nil))
      if HistoricalPollFormat.valid_guest_voters?(guest_voters, counts)
        fields[:guest_voters] = guest_voters unless guest_voters.nil?
      else
        issue("poll_ballot", id, "invalid native guest voter total; omitted")
      end
      @package.add("poll", **fields)
      true
    end

    def poll_ballots(topic, poll_id, options, table, poll_key, member_key, choice_key, guest:)
      unless @db.table_names.include?(table)
        issue("poll_ballot", topic, "native voter log absent; aggregate totals retained") if options.any? { |row| row.last.positive? }
        return
      end
      choices = options.map(&:first).each_with_index.to_h { |id, index| [id, index + 1] }
      ballots = HistoricalPollFormat::Ballots.new(options.map(&:last))
      batches("SELECT #{member_key},#{choice_key} FROM {prefix}#{table} WHERE #{poll_key}=#{Integer(poll_id)} ORDER BY #{member_key},#{choice_key}") do |member, choice|
        next if member == guest || member.to_i.zero?
        ballots.add((member if @members.include?(member)), choices[choice])
      end
      ballots.notices.each { |notice| issue("poll_ballot", topic, notice) }
      return unless ballots.consistent?
      ballots.selections.each do |member, choice|
        @package.add("poll_ballot", topic: topic, member: member, choice: choice)
      end
    end

    def subscriptions
      if phpbb?
        follow("SELECT topic_id,user_id FROM {prefix}topics_watch ORDER BY topic_id,user_id")
        follow("SELECT topic_id,user_id FROM {prefix}bookmarks ORDER BY topic_id,user_id", "bookmark")
      elsif smf?
        follow("SELECT id_topic,id_member FROM {prefix}log_notify WHERE id_topic>0 ORDER BY id_topic,id_member")
      else
        follow("SELECT tid,uid FROM {prefix}threadsubscriptions ORDER BY sid")
      end
    end

    def follow(sql, kind = "subscription")
      batches(sql) do |topic, member|
        next issue(kind, topic, "topic or account excluded") unless @topics.include?(topic) && @members.include?(member)
        @package.add("follow", kind: kind, topic: topic, member: member)
      end
    end

    def messages(history)
      last_id = 0
      drafts = NativeDraftLinks.new(@db, @engine, issue: method(:issue))
      drafts.watch_replies(@members, history: history)
      @mail_owners = {}
      adapter = MailItem.adapter(@db, @engine)
      if @engine == "mybb18"
        adapter.separate_drafts!
        adapter.copy_set = history.method(:mybb_copy_set)
      end
      adapter.read(members: @members, decode: method(:decode), plain: method(:plain_text), issue: method(:issue)) do |row|
        begin
          MailItem.validate!(row)
        rescue Invalid => error
          issue("message", row["id"], error.message)
          next
        end
        last_id = [last_id, row.fetch("id")].max
        fields = row.slice("id", "sender", "time", "body", "groups", "sent_labels")
        subject = row["subject"]
        if !MessageSubject.valid?(subject)
          issue("message_subject", row["id"], "invalid subject omitted")
        elsif MessageSubject.present?(subject)
          fields["subject"] = subject
        end
        ids = @engine == "mybb18" ? adapter.current_ids : [row["id"]]
        proofs = []
        deadline_state, cutoff = history.recover_mail_deadline(row, ids: ids) do |entry|
          proofs << NativeMailThreads.reference(entry)
        end
        head = adapter.current_head unless @engine == "mybb18"
        if deadline_state == :ambiguous
          issue("message_deadline", row["id"], "Earlier deadline could not be verified against changed native mail; letter omitted")
          next
        elsif deadline_state == :reallocated
          issue("message_deadline", row["id"], "Earlier deadline belongs to a different native letter; not attached")
        end
        details = history.recover_mail_details(row, ids: ids, cutoff: cutoff) || row["details"]
        fields["details"] = details if details
        if phpbb? && adapter.file_messages.key?(row["id"])
          @mail_owners[row["id"]] = row.fetch("sender")
        end
        deadline = @file_archive.enabled? ? @file_archive.match(row, ids: ids) : nil
        cutoff = [cutoff, deadline].compact.min
        fields["imported_until"] = cutoff if cutoff
        # Match other protected data against the actual native fallback
        # before substituting the original subject in the outgoing package.
        if (saved = history.recover_mail_subject(row, ids: ids))
          original, expires = saved
          fields["subject"] = original if original
          fields["imported_until"] = [fields["imported_until"], expires].compact.min
        end
        history.recover_mail_filing(row, ids: ids, adapter: adapter, issue: method(:issue), cutoff: fields["imported_until"])
        history.recover_mail_delivery(row, ids: ids, adapter: adapter, issue: method(:issue), cutoff: fields["imported_until"])
        history.recover_mail_receipts(row, ids: ids, adapter: adapter, issue: method(:issue), cutoff: fields["imported_until"])
        history.recover_mail_read_times(row, ids: ids, issue: method(:issue), cutoff: fields["imported_until"])
        row.fetch("recipients").each do |copy|
          next unless copy["read_at"] && fields["imported_until"] && copy["read_at"] >= fields["imported_until"]
          copy.delete("read_at")
          issue("mail_read_time", row["id"], "Read time outside the original letter's lifetime omitted")
        end
        trim_action_times(row, fields["imported_until"]) if fields["imported_until"]
        fields["sent_labels"] = row["sent_labels"] if row.key?("sent_labels")
        fields["sent_state"] = row["sent_state"] if row.key?("sent_state")
        if MailItem.direct?(row) && !@mail_owners.key?(row["id"]) && !deadline
          history.mail_threads.observe(row, "message", head, proofs)
          drafts.observe(row, "message", adapter)
          recipient = row.fetch("recipients").first
          fields["read_at"] = recipient["read_at"] if recipient.key?("read_at")
          @package.add("message", **fields, recipient: recipient.fetch("member"), read: recipient.fetch("read"))
        else
          history.mail_threads.observe(row, "mail_item", head, proofs)
          drafts.observe(row, "mail_item", adapter)
          fields["sent"] = row.fetch("sent")
          fields["recipients"] = row.fetch("recipients")
          @package.add("mail_item", **fields)
        end
      end
      if history.unresolved_mail_details.positive?
        issue("mail_details", 0, "#{history.unresolved_mail_details} protected letter details could not be verified against retained copies")
      end
      if history.unresolved_subjects.positive?
        issue("message_subject", 0, "#{history.unresolved_subjects} private subjects could not be verified against retained copies")
      end
      if history.unresolved_filings.positive?
        issue("mail_filing", 0, "#{history.unresolved_filings} protected private filing records could not be verified against retained copies")
      end
      if history.unresolved_read_times.positive?
        issue("mail_read_time", 0, "#{history.unresolved_read_times} protected read time records could not be verified against retained copies")
      end
      if history.unresolved_mail_receipts.positive?
        issue("mail_receipt", 0, "#{history.unresolved_mail_receipts} protected receipt records could not be verified against retained copies")
      end
      if history.unresolved_delivery_metadata.positive?
        issue("mail_delivery", 0, "#{history.unresolved_delivery_metadata} protected private status records could not be verified against retained copies")
      end
      drafts.export(@package, @members, history: history)
      NativeGroupMail.new(@db, @engine, issue: method(:issue)).export(@package,
        saved: history.group_mail, members: @members, after: last_id) do |entry, id|
        last_id = id
        history.mail_threads.archived(entry, id, "mail_item")
        @file_archive.match_group(entry, id)
      end
      NativeUndeliverableMail.new(@db, @engine, issue: method(:issue)).export(@package,
        saved: history.undeliverable_mail, members: @members, after: last_id) do |entry, id|
        history.mail_threads.archived(entry, id, entry.fetch("table"))
        @file_archive.match_undeliverable(entry, id) if entry["table"] == "mail_item"
      end
      history.mail_threads.export(@package, issue: method(:issue))
    end

    def trim_action_times(mail, deadline)
      sent = mail["sent_state"]
      if sent && sent["action_at"] && sent["action_at"] >= deadline
        sent.delete("action_at")
        issue("mail_delivery", mail["id"], "Sender action time outside the original letter's lifetime omitted")
      end
      mail["recipients"].each do |copy|
        next unless (stamp = copy.dig("state", "action_at")) && stamp >= deadline
        # The recipient still has the action flag, without a precise date.
        copy["state"] = copy["state"].except("action", "action_at")
        copy.delete("state") if copy["state"].empty?
        issue("mail_delivery", mail["id"], "Recipient action time outside the original letter's lifetime omitted")
      end
    end

    def media(history)
      @last_mail_file = 0
      last_file = 0
      media = NativeMedia.new(@db, @engine)
      @hidden_files&.prepare(media, @hidden_parents)
      media.read(mail_owners: @mail_owners, draft_owners: @draft_owners, posts: @posts) do |kind, bytes, attrs|
        if kind == "issue"
          @package.add(kind, **attrs)
        elsif %w[mail_file draft_file].include?(kind)
          @last_mail_file = [@last_mail_file, attrs.fetch(:id)].max if kind == "mail_file"
          @package.image(kind, bytes, **attrs)
        elsif %w[image attachment].include?(kind) ? @posts.include?(attrs.fetch(:post)) : @members.include?(attrs.fetch(:member))
          last_file = [last_file, attrs.fetch(:id)].max if %w[image attachment].include?(kind)
          @file_details.recover(history, kind, bytes, attrs) if SourceFile::TYPES.include?(kind)
          # Placement checks refer to the displayed JPEG on the native site.
          @photos.read_image(attrs.fetch(:post), attrs.fetch(:id), bytes) if kind == "image"
          bytes = @originals.recover(history, kind, bytes, attrs) if kind == "image" || kind == "avatar"
          @package.image(kind, bytes, **attrs)
        else
          issue(kind, attrs[:id] || attrs[:member], "post or account excluded")
        end
      end
      NativeArtwork.new(@db, @engine, media, issue: method(:issue)).export(@package,
        history: history, forums: @forums, topics: @topics, posts: @posts)
      @file_details.finish
      @originals.finish
      @post_files.export(@package, history, @posts, after: last_file)
      @hidden_files&.each_file(media, @hidden_parents) do |parent, id, name, bytes, downloads, source_file|
        HiddenFile.each_record(parent: parent, id: id, name: name, bytes: bytes, downloads: downloads, source_file: source_file) do |record|
          @package.add_history(record, preserved: true)
        end
      end
    end

    def exclusions
      issue("forum", @recycle_board, "SMF recycle board excluded from published discussions") if @recycle_board
      topic, post = if phpbb?
        ["topic_id FROM {prefix}topics", "post_id FROM {prefix}posts"]
      elsif smf?
        ["id_topic FROM {prefix}topics", "id_msg FROM {prefix}messages"]
      else
        ["tid FROM {prefix}threads WHERE visible<>-2", "pid FROM {prefix}posts WHERE visible<>-2"]
      end
      { "topic" => [topic, @topics], "post" => [post, @posts] }.each do |kind, (sql, seen)|
        batches("SELECT #{sql} ORDER BY 1") do |id|
          issue(kind, id, "removed, unapproved, moved or orphaned") unless seen.include?(id)
        end
      end
    end
  end
end
