module BoardMove
  # Commands are generated from these definitions only. The browser sends
  # option keys, never variable names or values.
  class GuideOptions
    Option = Data.define(:key, :title, :description) do
      def setting
        return "#{key.upcase}=yes" if key.start_with?("restore_")
        return "MESSAGE_HISTORY=retained" if key == "retained_mail"
        "PRESERVE_#{key.upcase}=yes"
      end
    end

    def self.for(engine, incoming:)
      phpbb = engine.start_with?("phpbb")
      smf = engine.start_with?("smf")
      mybb = engine == "mybb18"
      choices = [
        Option.new("image_originals", "Original photos", "Keep the source files, including any location or camera metadata."),
        Option.new("post_files", "Held attachments and original file details",
          "Keep held uploads for review, plus original filenames, comments and dates. Upload dates may be visible on phpBB and MyBB."),
        Option.new("hidden_files", "Files on hidden posts", "Keep private copies of attachments on pending and removed posts."),
        Option.new("group_mail", "Group messages", "Keep letters with unsupported group addresses in private history."),
        Option.new("undeliverable_mail", "Letters the destination cannot deliver",
          "Save supported letters privately for a later return. To keep their attachments, select Message attachments too."),
        Option.new("mail_files", "Message attachments", "Keep private files for return. Include group messages for letters sent to groups.")
      ]
      if phpbb
        choices << Option.new("drafts", "Forum and message drafts",
          "Keep forum draft details and uploads, plus addresses, reply links and expiry for unsent private messages.")
      elsif engine == "smf20"
        choices << Option.new("drafts", "Unsent drafts",
          "Keep forum drafts, uploads and unsent private messages in encrypted history. SMF 2.0 has no draft editor.")
      else
        choices << Option.new("drafts", "Drafts and deadlines",
          "Keep forum drafts and uploads in encrypted history. Preserve private message draft deadlines on return.")
      end
      if incoming
        choices << Option.new("visibility", "Original visibility preferences",
          "Let members check their earlier privacy choices after claiming an account. Public presence and email stay off.")
        if smf
          choices << Option.new("smf_cases", "Approvals and warning notices",
            "Review original SMF queue entries and warning text privately. Nothing is approved or sent. No automatic expiry.")
        elsif mybb
          choices << Option.new("mail_receipts", "Private message receipts",
            "Keep pending and completed receipt settings with surviving MyBB copies. No new requests are sent.")
        end
      end
      if phpbb || !incoming
        description = incoming ? "Keep phpBB reports and unmatched flags. No automatic expiry." :
          "Keep unexpired RubyBoard reports with their original 90-day deadline."
        choices << Option.new("message_reports", "Private message reports",
          "#{description} Only an authorised independent operator should review a case offline.")
      end
      unless incoming
        choices << Option.new("access", "Original access rules",
          "Keep an encrypted copy of groups, memberships, rules and bans, including private addresses. No automatic expiry.")
        unless engine == "phpbb30"
          choices << Option.new("restore_watches", "Restore matching watch settings",
            "Apply compatible saved preferences to matching records on a stopped copy. No new subscriptions or announcements.")
        end
        if phpbb || mybb
          choices << Option.new("restore_mail_smileys", "Restore smiley settings in private letters",
            "Use the earlier smiley switch on verified copies. Escaped text can still display as literal characters.")
        end
        if mybb
          choices << Option.new("restore_mail_receipts", "Restore completed MyBB receipts",
            "Make a verified completed receipt visible to the original sender. Pending requests stay inactive.")
          choices << Option.new("restore_notepads", "Restore personal notepads",
            "Copy private writing to each new MyBB account. Existing notes are never replaced.")
          choices << Option.new("restore_staff_notes", "Restore staff notes about accounts",
            "Make earlier comments available to MyBB staff with permission to view user notes. Review the audience first.")
          choices << Option.new("restore_topic_ratings", "Restore MyBB topic ratings",
            "Rebuild scores from verified member votes. Keep disputed votes private and never replace a current vote.")
        end
        if smf
          choices << Option.new("restore_board_reads", "Restore SMF board visits",
            "Use matching posts to recover visited boards on a stopped copy. Keep existing visits and individual topic positions.")
        end
        return choices
      end

      if mybb
        choices << Option.new("notepads", "Personal notepads",
          "Retain private member writing. Only the matching member can open the notepad after claiming the account.")
        choices << Option.new("staff_notes", "Staff notes about accounts",
          "Keep the separate MyBB staff field in encrypted storage. Never included in a member download.")
      end
      archive = if phpbb
        "Forum layout, topic details, word filters, restricted names and custom BBCode definitions."
      elsif mybb
        "Forum layout, polls, thread labels and ratings, announcements, moderator notes, group requests, reputation and editor rules."
      else
        "Category and board settings, topic and poll details, group moderators and membership applications." +
          (engine == "smf21" ? " Includes mention history." : "")
      end
      choices << Option.new("community", "Original community records",
        "#{archive} Private review only. These copies have no automatic expiry.")

      configuration = if phpbb
        "File extension rules and the staff directory."
      elsif mybb
        "Templates, themes, upload types, moderation tools, rules, saved admin views and private notes."
      else
        "Paid membership plan definitions, including prices and completion messages. Payments are excluded."
      end
      choices << Option.new("configuration", "Original board configuration",
        "#{configuration} Keep for private review only. No settings are applied and the archive does not expire.")
      choices << Option.new("watches", "Original watch settings",
        "Keep original subscription details or topic mutes in private history where supported. No automatic expiry.")

      if %w[phpbb31 phpbb32 phpbb33 smf21].include?(engine)
        choices << Option.new("alerts", "Earlier notifications",
          "Let members see the date, category and read status of earlier alerts. No alerts are sent. The archive has no automatic expiry.")
      end
      if smf
        choices << Option.new("hidden_polls", "Confidential polls",
          "Keep withheld poll results and voter records for private offline review. These copies have no automatic expiry.")
        choices << Option.new("board_reads", "SMF board visits",
          "Keep the last visit marker for each board. A visit never marks individual topics as read.")
        choices << Option.new("subscriptions", "Paid membership history",
          "Keep dates, original identifiers and status for private review. No billing or access changes. No automatic expiry.")
        choices << Option.new("crawlers", "Search engine visits",
          "Keep daily totals by crawler. Request logs and network addresses stay behind.")
      elsif mybb
        choices << Option.new("staff_history", "Staff activity and broadcasts",
          "Keep control panel actions, promotions, delayed moderation and original broadcast text privately. No jobs or mail run. No automatic expiry.")
      end

      choices << Option.new("retained_mail", "Older private messages", "Allow another 180 days to read older surviving copies where policy permits.")
      if mybb
        choices << Option.new("inbox_records", "Pending buddy requests",
          "Keep each request for its sender only. No contacts or invitations will be created.")
      else
        choices << Option.new("inbox_records", "Inbox rules",
          "Let members read their old message filters privately. The rules stay off, including automatic deletion.")
      end
      choices << Option.new("artwork", "Smileys and post icons", "Copy artwork for review. Check usage rights before publishing.")
      if smf
        choices << Option.new("smiley_catalog", "Original SMF smiley list",
          "Save codes, file assignments and set names privately, even if images are missing. Select Smileys and post icons for the files themselves.")
      end
      choices << Option.new("ranks", "Member ranks", "Save titles and thresholds for the owner to review.")
      if %w[phpbb31 phpbb32 phpbb33].include?(engine)
        choices << Option.new("notices", "Contact page notice", "Keep the original wording and form status for private review, even if the form is off.")
      end
      if phpbb || mybb
        choices << Option.new("reasons", "Report reasons", "Keep the original choices for review. Only an owner can enable a new option for posts.")
        choices << Option.new("forum_rules", "Forum rules", "Keep the original wording privately until you choose where to show it.")
      end
      if mybb
        choices << Option.new("help", "Help pages", "Archive MyBB help sections and entries. Back up the language files separately.")
      end
      if smf || mybb
        choices << Option.new("calendar", "Calendar", "Save events and holidays privately. Events may contain personal details.")
        description = smf ? "Save daily counts of visits, posts, topics, registrations and peak activity." :
          "Save historical totals for members, topics and posts. These are cumulative snapshots."
        choices << Option.new("activity", "Forum statistics", description)
      end
      choices
    end
  end
end
