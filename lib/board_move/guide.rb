module BoardMove
  # The same allowlisted instructions are used on screen and in the text
  # download. Never interpolate shell fragments supplied by a browser.
  class Guide
    PROFILES = {
      "phpbb33" => "phpBB 3.3", "phpbb32" => "phpBB 3.2", "phpbb31" => "phpBB 3.1", "phpbb30" => "phpBB 3.0",
      "smf21" => "SMF 2.1", "smf20" => "SMF 2.0", "mybb18" => "MyBB 1.8"
    }.freeze
    DIRECTIONS = { "in" => "Bring a forum into RubyBoard", "out" => "Move from RubyBoard" }.freeze
    Step = Data.define(:title, :description, :commands)

    attr_reader :engine, :direction, :options, :selected, :restore, :restorations

    def initialize(engine:, direction:, keep: [], restore: {})
      raise Invalid, "Choose a forum version and direction." unless PROFILES.key?(engine) && DIRECTIONS.key?(direction)
      @engine, @direction = engine, direction
      choices = GuideOptions.for(engine, incoming: incoming?)
      @options = (spanish? ? choices.map { |choice| spanish_option(choice) } : choices).freeze
      unless keep.is_a?(Array) && keep.length <= options.length && keep.all?(String)
        raise Invalid, "Choose options for this route."
      end
      @selected = (options.map(&:key) & keep).freeze
      raise Invalid, "Choose each available option only once." if selected.length != keep.length
      @restorations = incoming? ? [] : GuideRestoration.for(engine)
      unless restore.is_a?(Hash) && (restore.keys - restorations.map(&:key)).empty?
        raise Invalid, "Choose a saved copy for this destination."
      end
      @restore = restorations.to_h { |option| [option.key, option.select_catalog(restore.fetch(option.key, nil))] }.compact.freeze
    end

    def title
      from, to = incoming? ? [profile, "RubyBoard"] : ["RubyBoard", profile]
      label(:towards, from: from, to: to)
    end

    def option_groups
      options.chunk do |option|
        case option.key
        when "image_originals", "post_files", "hidden_files", "group_mail", "undeliverable_mail", "mail_files", "drafts"
          :files
        when "retained_mail", "inbox_records" then :inbox
        when "artwork", "smiley_catalog", "ranks", "notices", "reasons", "forum_rules", "help", "calendar", "activity"
          :board
        when /\Arestore_/ then :restore
        else :archive
        end
      end
    end

    def summary
      choices = [label(:selected, chosen: selected.size, total: options.size)]
      choices << label(:restoring, saved: restore.size) if restorations.any?
      choices << label(selected.include?("retained_mail") ? :retained : :recent) if incoming?
      [
        [label(:carry), label(:base)],
        [label(:choice), choices.join(" ")],
        [label(:backup), label(incoming? ? :incoming_backup : :outgoing_backup)],
        [label(:access), label(incoming? ? :inbound : :outbound)],
        [profile, label("#{engine.delete('0-9')}_#{direction}")]
      ]
    end

    def steps
      instructions = [
        Step.new("Make two offline copies",
          "Back up the original database, configuration, files and keys. Restore and test the backup first. " \
          "Use a stopped source clone and a fresh destination with outgoing mail disabled. " \
          "Start in a fresh shell on each host with no previous transfer options set. Run from the RubyBoard release directory. Replace the paths below with private local paths on each host.#{installation_note}",
          ["umask 077", "export OFFLINE_COPY=yes DIRECTORY=/srv/private/transfer-001",
            "export HISTORY_KEY_FILE=/srv/board-keys/club.history"] + preservation_commands),
        Step.new("Prepare the source",
          "Use a fresh transfer directory outside the web root. Create the separate key once. If this source already " \
          "has a protected archive, use its existing key and skip key creation.#{source_note}\n\n" \
          "Check your retention policy before keeping files and mail. See docs/imports/native-media.md and docs/imports/private-correspondence.md. " \
          "Keep the history table and its key for a return move.#{archive_note}",
          ['install -d -m 700 "$DIRECTORY" /srv/board-keys', 'bin/forum-move history-key "$HISTORY_KEY_FILE"']),
        Step.new("Read #{incoming? ? profile : 'RubyBoard'}",
          "#{incoming? ? native_settings : rubyboard_settings} Check the inventory, history count and every exclusion. " \
          "Encrypt the complete transfer and send the key separately. Verify the checksum on the other host.",
          (incoming? ? native : rubyboard) + [extract, summary_command, 'bin/forum-move inspect "$DIRECTORY"'] + case_review),
        Step.new("Try the move on #{incoming? ? 'RubyBoard' : profile}",
          "Repeat step 1's environment settings on the destination. Use the transferred directory and key. " \
          "#{incoming? ? rubyboard_settings : native_settings} #{trial_notes}",
          destination + ['bin/forum-move inspect "$DIRECTORY"', write]),
        Step.new("Check the result before committing",
          "Read every warning and check names, access, media and private data. The trial rolls back the imported rows. " \
          "Stop if anything looks wrong. To keep the changes, replace reviewed_digest with the APPLY value from the trial.",
          ["APPLY=reviewed_digest #{write}"] + (incoming? ? ["bin/board task board:verify_access",
            "install -d -m 700 /srv/private/reader-review-001",
            "FILE=/srv/private/reader-review-001/initial.jsonl bin/board task board:compare_readers"] : ['bin/forum-move check-history ' + engine + ' "$HISTORY_KEY_FILE"'])),
        Step.new("Keep the original available for rollback",
          "#{after_move} Compare counts, permissions, search, attachments, poll results and private inbox copies. " \
          "#{photo_review} Follow an old post link and check a quoted reply. " \
          "Try a guest, member, moderator and restricted account. Keep both sites offline until you can account for " \
          "every difference. Run compare-content on the two packages. Check converted pictures even when byte changes are expected. " \
          "Run compare-history only if the original package has protected history. Schedule expiry cleanup. " \
          "See docs/imports/private-moves.md and docs/imports/protected-history.md.",
          ["install -d -m 700 /srv/private/return-001", read_back,
            'bin/forum-move compare-content "$DIRECTORY" /srv/private/return-001',
            'bin/forum-move compare-history "$DIRECTORY" /srv/private/return-001'] + access_check)
      ]
      spanish? ? spanish_steps(instructions) : instructions
    end

    def text
      lines = ["RubyBoard · #{title}", label(:subtitle), ""]
      summary.each { |heading, detail| lines << "#{heading} · #{detail}" }
      lines << label(:show_detail) << ""
      steps.each_with_index do |step, index|
        lines << "#{index + 1}. #{step.title}" << step.description
        step.commands.each { |command| lines << "    #{command}" }
        lines << ""
      end
      lines << label(:reference)
      options.each do |option|
        mark = selected.include?(option.key) ? "x" : " "
        lines << "[#{mark}] #{option.title} (#{option.setting})" << option.description
      end
      lines.join("\n")
    end

    private

    def label(key, **data) = I18n.t("move_summary.route.#{key}", **data)
    def incoming? = direction == "in"
    def spanish? = I18n.locale.to_s == "es-ES"

    def spanish_option(option)
      key = case option.key
      when "message_reports" then "message_reports_#{direction}"
      when "community", "configuration" then "#{option.key}_#{engine.delete('0-9')}"
      when "inbox_records" then engine == "mybb18" ? "inbox_requests" : "inbox_records"
      else option.key
      end
      title, description = I18n.t!("move_checklist.options.#{key}")
      option.with(title: title, description: description)
    end

    # Commands come from the same validated choices in both languages.
    def spanish_steps(instructions)
      stages = %i[copies source extract trial commit compare]
      source, destination = incoming? ? %i[native local] : %i[local native]
      notes = {
        copies: ([:install] if incoming?), source: ([:settings] unless incoming?),
        extract: [source], trial: [destination, "trial_#{direction}"], compare: ["after_#{direction}", :media]
      }
      stages.zip(instructions).map do |stage, step|
        title, description = I18n.t!("move_checklist.steps.#{stage}")
        lines = [description]
        Array(notes[stage]).each { |key| lines << I18n.t!("move_checklist.#{key}") }
        references = step.description.scan(%r{docs/[a-z_/-]+\.md}).uniq
        lines << references.join(" · ") if references.any?
        step.with(title: title, description: lines.join("\n\n"))
      end
    end

    def summary_command
      'bin/forum-move summary "$DIRECTORY"' + (spanish? ? " --es" : "")
    end

    def profile = PROFILES.fetch(engine)
    def preservation_commands
      options.filter_map do |option|
        next if option.key == "retained_mail" || !selected.include?(option.key)
        "export #{option.setting}"
      end
    end

    def case_review
      return [] if (selected & %w[message_reports smf_cases]).empty?
      ['bin/forum-move review-cases "$DIRECTORY" /srv/private/case-index.jsonl']
    end

    def access_check
      return [] unless selected.include?("access")
      ['bin/forum-move compare-access "$DIRECTORY" /srv/private/return-001']
    end

    def archive_note
      guides = {
        "community" => "community-history", "configuration" => "community-history", "access" => "access-snapshots",
        "watches" => "watch-history", "restore_watches" => "watch-history",
        "alerts" => "alert-history", "staff_history" => "staff-history",
        "message_reports" => "message-cases", "smf_cases" => "smf-cases", "visibility" => "member-visibility",
        "mail_receipts" => "private-mail-receipts", "restore_mail_receipts" => "private-mail-receipts",
        "restore_mail_smileys" => "private-letter-details",
        "notepads" => "member-notes", "restore_notepads" => "member-notes",
        "staff_notes" => "member-notes", "restore_staff_notes" => "member-notes",
        "restore_topic_ratings" => "topic-ratings",
        "hidden_polls" => "historical-polls",
        "board_reads" => "smf-history-details", "restore_board_reads" => "smf-history-details",
        "subscriptions" => "smf-history-details", "crawlers" => "smf-history-details",
        "undeliverable_mail" => "private-correspondence",
        "smiley_catalog" => "smiley-catalog", "inbox_records" => "inbox-records", "notices" => "contact-notices", "reasons" => "report-reasons", "activity" => "activity-history", "calendar" => "calendar-archive", "help" => "mybb-help",
        "artwork" => "forum-artwork", "ranks" => "forum-ranks"
      }
      references = selected.filter_map { |key| "docs/imports/#{guides[key]}.md" if guides.key?(key) }.uniq
      references << "docs/admin/forum-rules.md" if selected.include?("forum_rules")
      return "" if references.empty?
      "\n\nReview the saved originals before adopting any changes. See #{references.to_sentence}."
    end

    def native_settings
      "Use the database socket, account, table prefix and media root from the #{profile} copy. " \
      "Before transferring mail, review PRESERVE_GROUP_MAIL and PRESERVE_MAIL_FILES in docs/imports/private-moves.md and docs/imports/private-correspondence.md. " \
      "Install Trilogy 2.13.3 and check the media paths in docs/imports/native-media.md. Omit DB_PASSWORD_FILE for socket authentication.#{draft_note}"
    end

    def draft_note
      note = if !selected.include?("drafts")
        "Select #{options.find { |option| option.key == 'drafts' }.title} to include protected forum drafts and uploads."
      elsif incoming?
        "Use the history key from the original move to read protected forum draft details and uploads."
      else
        "Use the same history key and draft setting on the PHP host for the trial, the approved move and the return read."
      end
      if engine.start_with?("phpbb")
        note += " To recover addresses for unsent private messages, keep the protected copy alongside phpBB’s draft text."
      elsif %w[smf21 mybb18].include?(engine)
        note += " Check the expiry of private drafts in the native editor separately."
      end
      "\n\n#{note} See docs/imports/forum-drafts.md."
    end

    def native
      ["export DB_SOCKET=/run/mysqld/mysqld.sock DB_NAME=club_clone DB_USER=club_operator",
        "export DB_PASSWORD_FILE=/srv/private/database-password",
        "export PREFIX=#{engine.delete('0-9')}_ MEDIA_ROOT=/srv/private/club-clone"]
    end

    def rubyboard_settings = "Use the hostname and data directory of the installed, stopped RubyBoard clone."
    def rubyboard = ["export RUBYBOARD_HOST=club.example.org RUBYBOARD_DATA=/srv/private/rubyboard-clone"]
    def extract = incoming? ? "bin/forum-move read #{engine} \"$DIRECTORY\"" : "bin/board task board:move_out"
    def write = incoming? ? "bin/board task board:move_in" : "bin/forum-move write #{engine} \"$DIRECTORY\""

    def read_back
      if incoming?
        "DIRECTORY=/srv/private/return-001 bin/board task board:move_out"
      else
        "bin/forum-move read #{engine} /srv/private/return-001"
      end
    end

    def destination
      if incoming?
        policy = selected.include?("retained_mail") ? "retained" : "recent"
        rubyboard + ["export SOURCE=club-archive MESSAGE_HISTORY=#{policy}"]
      else
        commands = restorations.filter_map do |option|
          option.command(restore[option.key]) if restore.key?(option.key)
        end
        native + ["bin/forum-move prepare-history #{engine} \"$HISTORY_KEY_FILE\""] + commands
      end
    end

    def installation_note
      return "" unless incoming?
      " For a new destination, use bin/board init --empty to skip starter forums. Complete /setup with your " \
        "local owner account and stop the board before importing. Expect one extra owner in a fresh board's comparison."
    end

    def source_note
      return "" if incoming?
      " Exports use the current board settings. To return an original set instead, export SITE_SETTINGS_SOURCE=club-archive before reading."
    end

    def restoration_notes
      return "" if restore.empty?
      notes = restorations.filter_map do |option|
        "#{option.title}. #{option.description} See docs/imports/#{option.documentation}.md." if restore.key?(option.key)
      end
      "\n\n" + notes.join("\n") + "\nCheck the selected catalog IDs against restore_candidates in the inspection. " \
        "Compare the number of records restored with the trial. Check skipped records and conflicts before opening the board."
    end

    def trial_notes
      if incoming?
        policy = if selected.include?("retained_mail")
          "You chose older mail. Confirm that your policy allows a new 180-day reading period for surviving copies."
        else
          "Recent mail covers 180 days. Choose Older private messages only if your policy allows longer retention."
        end
        "Choose a fresh source name. Check earlier links and the audience for global announcements. #{policy}"
      else
        "The one-time prepare-history command creates a separate InnoDB table that stays in place after the trial. " \
        "Skip it if the table already exists and verify its key. Review private profile field compatibility before importing. " \
        "Native board settings stay unchanged by default. Review the separate site settings option before both runs. See docs/imports/moving-settings.md.#{restoration_notes}"
      end
    end

    def photo_review
      case engine
      when "smf20"
        "SMF 2.0 displays photos below the post. Keep the history table and its key for a return move."
      when "smf21"
        "Check a photo between paragraphs. SMF needs attachment BBC enabled to show it there."
      else
        "Check a photo between paragraphs and a separate download on the same post."
      end
    end

    def after_move
      if incoming?
        "Check wider and unknown permissions in the reader report. Use a new private report file each time. Open Board settings to choose which public settings to adopt. Review rules, unmapped memberships, " \
        "protected history and held post files in Import & export. Check original drafts. Review private files offline with bin/board task board:mail_files or bin/board task board:draft_files. Imported accounts start disabled."
      else
        "Check private file readers, unsent drafts and expiry against docs/imports/private-correspondence.md and docs/imports/forum-drafts.md. Rebuild native indexes, counts, permissions and caches. Read the result back into a new transfer directory."
      end
    end
  end
end
