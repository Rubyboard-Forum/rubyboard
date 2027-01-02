module BoardTransfer
  # The PHP forum host needs only Ruby, Trilogy and the selected adapters.
  # Keep connection details out of arguments and database errors out of logs.
  class Command
    PREFIXES = { "phpbb" => "phpbb_", "smf" => "smf_", "mybb" => "mybb_" }.freeze

    def initialize(arguments, private_move:)
      @private_move = private_move
      @action, @engine, @path = arguments
      profiles = private_move ? BoardMove::ENGINES : ENGINES - ["rubyboard"]
      allowed = %w[read write]
      allowed += %w[prepare-history check-history prune-history forget-access forget-profile forget-drafts forget-inbox forget-images forget-file-details forget-post-files forget-hidden-file] if private_move
      unless arguments.size == 3 && profiles.include?(@engine) && allowed.include?(@action)
        target = private_move ? "/private/transfer" : "/private/file.jsonl"
        abort "Usage: #{$PROGRAM_NAME} #{allowed.join('|')} #{profiles.join('|')} #{target}"
      end
      if (private_move || @action == "write") && ENV["OFFLINE_COPY"] != "yes"
        abort "Use a stopped, disposable clone and set OFFLINE_COPY=yes"
      end
    end

    def run
      require "trilogy"
      connection = connect
      @db = Database.new(connection, ENV.fetch("PREFIX", PREFIXES.fetch(@engine.delete("0-9"))))
      case @action
      when "read" then extract
      when "write" then import
      else history
      end
    rescue LoadError => error
      unless error.path == "trilogy"
        abort "A migration component could not be loaded. Check the release files and installed dependencies."
      end
      abort "Install the separate database driver on the migration host with gem install trilogy -v 2.13.3"
    rescue Invalid, ArgumentError, KeyError, SystemCallError => error
      abort error.message
    rescue Trilogy::Error => error
      abort "Database operation failed (#{error.class}). Inspect the clone, schema, encoding and permissions."
    ensure
      connection&.close
    end

    private

    def connect
      socket = ENV.fetch("DB_SOCKET")
      abort "Use an absolute local socket path" unless socket.start_with?("/") && File.socket?(socket)
      password = if ENV["DB_PASSWORD_FILE"]
        path = Pathname.new(ENV["DB_PASSWORD_FILE"])
        abort "Use a private password file" unless path.file? && !path.symlink? && path.stat.owned? && (path.stat.mode & 0o077).zero?
        path.read.chomp
      end
      Trilogy.new(socket: socket, database: ENV.fetch("DB_NAME"), username: ENV.fetch("DB_USER"),
        password: password, encoding: "utf8mb4")
    end

    def history
      outside = ENV["MEDIA_ROOT"] ? [Pathname.new(ENV["MEDIA_ROOT"]).realpath] : []
      key = BoardMove::HistoryCipher.load!(@path, outside: outside)
      store = BoardMove::NativeHistoryStore.new(@db, @engine, key)
      if @action == "prepare-history"
        store.prepare!
        puts "Created a separate history table. Use HISTORY_KEY_FILE for private moves."
      elsif @action == "forget-profile"
        member = ENV.fetch("PROFILE_MEMBER", "")
        unless /\A[1-9][0-9]{0,18}\z/.match?(member)
          raise Invalid, "Set PROFILE_MEMBER to the native member ID"
        end
        apply = ENV["APPLY"]
        removed, review = store.remove_profile(member: Integer(member, 10), apply: apply)
        puts JSON.generate(profile_records: removed)
        puts apply ? "Selected protected profile originals removed. Native fields remain." : "Rolled back. Review before rerunning with APPLY=#{review}"
      elsif @action == "forget-drafts"
        owner = ENV.fetch("DRAFT_OWNER", "")
        unless BoardMove::ENGINES.include?(@engine) && /\A[1-9][0-9]{0,18}\z/.match?(owner)
          raise Invalid, "Choose a supported private migration profile and set DRAFT_OWNER to the native member ID"
        end
        apply = ENV["APPLY"]
        removed, review = store.remove_drafts(owner: Integer(owner, 10), apply: apply)
        puts JSON.generate(draft_records: removed)
        if apply
          puts @engine == "smf20" ? "Selected drafts removed." : "Selected protected draft records removed. Any native drafts remain."
        else
          puts "Rolled back. Review before rerunning with APPLY=#{review}"
        end
      elsif @action == "forget-access"
        apply = ENV["APPLY"]
        removed, review = store.remove_access_snapshot(origin: ENV["ACCESS_SNAPSHOT"], apply: apply)
        puts JSON.generate(snapshot_parts: removed)
        puts apply ? "Access snapshot removed. Current permissions are unchanged." : "Rolled back. Review before rerunning with APPLY=#{review}"
      elsif @action == "forget-inbox"
        member = ENV.fetch("INBOX_MEMBER", "")
        unless BoardMove::ENGINES.include?(@engine) && /\A[1-9][0-9]{0,18}\z/.match?(member)
          raise Invalid, "Choose a supported private migration profile and set INBOX_MEMBER to the native member ID"
        end
        apply = ENV["APPLY"]
        removed, review = store.remove_inbox(member: Integer(member, 10), apply: apply)
        puts JSON.generate(inbox_records: removed)
        puts apply ? "Selected protected inbox records removed." : "Rolled back. Review before rerunning with APPLY=#{review}"
      elsif @action == "forget-hidden-file"
        require_relative "../board_move/hidden_file_selection"
        selection = BoardMove::HiddenFileSelection.new(ENV["HIDDEN_FILE"])
        apply = ENV["APPLY"]
        removed, review = store.remove_hidden_file(selection, apply: apply)
        puts JSON.generate(historical_file_records: removed)
        puts apply ? "Removal applied." : "Rolled back. Review before rerunning with APPLY=#{review}"
      elsif @action == "forget-file-details"
        choice = ENV.fetch("DETAILS_POST", "")
        unless choice == "all" || /\A[1-9][0-9]{0,18}\z/.match?(choice)
          raise Invalid, "Set DETAILS_POST to a native post ID or all"
        end
        post = choice == "all" ? "all" : Integer(choice, 10)
        apply = ENV["APPLY"]
        removed, review = store.remove_file_details(post: post, apply: apply)
        puts JSON.generate(file_details: removed)
        puts apply ? "Selected file details removed. Live files remain." : "Rolled back. Review before rerunning with APPLY=#{review}"
      elsif @action == "forget-post-files"
        choice = ENV.fetch("HELD_POST", "")
        unless choice == "all" || /\A[1-9][0-9]{0,18}\z/.match?(choice)
          raise Invalid, "Set HELD_POST to a native post ID or all"
        end
        post = choice == "all" ? "all" : Integer(choice, 10)
        apply = ENV["APPLY"]
        removed, review = store.remove_post_files(post: post, apply: apply)
        puts JSON.generate(held_file_records: removed)
        puts apply ? "Selected held files removed." : "Rolled back. Review before rerunning with APPLY=#{review}"
      elsif @action == "forget-images"
        require_relative "../board_move/image_removal"
        selection = BoardMove::ImageRemoval.new(ENV["IMAGE_ORIGINAL"])
        apply = ENV["APPLY"]
        removed, review = store.remove_image_originals(kind: selection.kind, id: selection.id, apply: apply)
        puts JSON.generate(original_records: removed)
        puts apply ? "Selected originals removed." : "Rolled back. Review before rerunning with APPLY=#{review}"
      elsif @action == "prune-history"
        apply = ENV["APPLY"]
        removed, review = store.prune(apply: apply)
        puts JSON.generate(expired: removed)
        puts apply ? "Expired records removed." : "Rolled back. Review before rerunning with APPLY=#{review}"
      else
        counts = Hash.new(0)
        @db.snapshot do
          store.read { |row| counts[BoardMove::HistoryRecord.expired?(row) ? "expired" : row.fetch("kind")] += 1 }
        end
        puts JSON.generate(history: counts.sort.to_h)
      end
    end

    def extract
      if @private_move
        puts BoardMove::NativeSource.new(@db, @engine).read(@path).to_json
        warn "Protected history excluded. Set HISTORY_KEY_FILE to include it." unless ENV.key?("HISTORY_KEY_FILE")
        puts "Sensitive records. Review exclusions in records.jsonl offline."
      else
        ids = ENV["FORUMS"]&.split(",")&.map { |id| Integer(id, 10) }
        puts Source.new(@db, @engine).read(@path, ids: ids).to_json
        puts "Private file. Only approved discussion text is included. Check the source before retiring it."
      end
    end

    def import
      apply = ENV["APPLY"]
      target = @private_move ? BoardMove::NativeTarget.new(@db, @engine) : Target.new(@db, @engine, forum_map)
      if apply && @private_move && ENV["RECEIPT"]
        BoardTransfer.new_file(ENV["RECEIPT"]) do |file|
          puts target.write(@path, apply: apply).to_json
          write_receipt(file, target)
        end
      else
        puts target.write(@path, apply: apply).to_json
      end
      if @private_move
        puts JSON.generate(move_summary: BoardMove::Summary.native(target, applied: apply))
        puts "#{target.accounts.aliases.size} renamed members. #{target.issues.size} items to review."
        puts JSON.generate(phpbb_participation: target.participation) if target.participation
        puts JSON.generate(restorations: target.restorations) if target.restorations.any?
        puts JSON.generate(archived_access: target.archived_access_counts) if target.archived_access_counts
        target.issues.each { |issue| puts issue.to_json }
        puts JSON.generate(warnings_by_kind: BoardMove::Inventory.warning_counts(target.issues)) if target.issues.any?
      end
      puts apply ? "Committed. Rebuild indexes, counters and permissions on the offline clone." : "Rolled back. Review before rerunning with APPLY=#{target.approval}"
    end

    def write_receipt(file, target)
      file.puts JSON.generate(engine: @engine, package: target.package.approval, approval: target.approval)
      { member: target.accounts.ids, group: target.group_ids, forum: target.forums, topic: target.topics, post: target.posts }.each do |kind, map|
        map.each { |source, destination| file.puts JSON.generate(kind: kind, source: source, destination: destination) }
      end
      summary = { complete: true, review: target.issues.size, warnings_by_kind: BoardMove::Inventory.warning_counts(target.issues) }
      summary[:archived_access] = target.archived_access_counts if target.archived_access_counts
      summary[:phpbb_participation] = target.participation if target.participation
      summary[:restorations] = target.restorations if target.restorations.any?
      file.puts JSON.generate(summary)
      file.flush
      file.fsync
    rescue SystemCallError, IOError
      abort "The native database committed but its receipt is incomplete. Do not retry on this copy."
    end

    def forum_map
      pairs = ENV.fetch("MAP").split(",").map do |pair|
        raise Invalid, "Use MAP=1:4,2:7" unless /\A[1-9]\d*:[1-9]\d*\z/.match?(pair)
        pair.split(":").map(&:to_i)
      end
      raise Invalid, "Duplicate source forum" unless pairs.to_h.size == pairs.size
      pairs.to_h
    end
  end
end
