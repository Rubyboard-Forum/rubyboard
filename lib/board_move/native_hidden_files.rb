require "cgi"
require "set"
require_relative "history_record"
require_relative "source_file"

module BoardMove
  # A separate, opaque evidence stream for accepted native pending/removed
  # post history. Never use a file's uploader, a current discussion ID or a
  # synthetic parent to manufacture a link to an archived post.
  class NativeHiddenFiles
    BATCH = 250
    MAX_NAME = 1024
    FileRecord = Struct.new(:id, :parent, :name, :path, :signature, :downloads, :source_file)

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @source_files = BoardMove.preserve_hidden_files? && BoardMove.preserve_post_files?
      @phpbb = engine.start_with?("phpbb")
      @smf = engine.start_with?("smf")
    end

    # Call before NativeMedia#read so even an aliased ordinary attachment,
    # avatar or PM cannot publish the selected historical file's bytes.
    def prepare(media, parents)
      @prepared_media, @prepared_parents = media, parents
      @files, @inodes, @paths = [], {}, Set.new
      accepted = parents.keys.select { |id| parent?(parents[id], id) }
      if accepted.any?
        accepted.each_slice(BATCH) do |ids|
          candidate_rows(ids) do |values|
            index_candidate(media, parents, values)
          end
        end
        unless @inodes.empty?
          media.each_hidden_file_reference do |path|
            key = media.hidden_file_signature(path).first(2)
            @inodes[key] += 1 if @inodes.key?(key)
          rescue Invalid, SystemCallError, ArgumentError
            # No safe file at this reference. Candidate failures are reported
            # during the first pass, without disclosing any stored path.
            next
          end
        end
      end
      media.guard_hidden_files(@inodes.keys, paths: @paths)
    end

    def each_file(media, parents)
      prepare(media, parents) unless @prepared_media.equal?(media) && @prepared_parents.equal?(parents)
      @files.each do |file|
        if @inodes[file.signature.first(2)] != 1 || file.signature[2] != 1
          @issue.call("hidden_file", file.id, "Historical file shares native storage; omitted")
          next
        end
        begin
          bytes = media.hidden_file_bytes(file.path, file.signature)
        rescue Invalid, SystemCallError
          @issue.call("hidden_file", file.id, "Historical file changed or unavailable; omitted")
          next
        end
        yield file.parent, file.id, file.name, bytes, file.downloads, file.source_file
      end
    end

    private

    def identity_fields
      if @phpbb
        %w[post_id topic_id forum_id poster_id post_time]
      elsif @smf
        %w[id_msg id_topic id_board id_member poster_time]
      else
        %w[pid tid fid uid dateline]
      end
    end

    def parent?(row, id)
      valid = HistoryRecord.id?(id) && row.is_a?(Hash) && row["engine"] == @engine &&
        row["table"] == (@smf ? "messages" : "posts") && %w[pending removed].include?(row["kind"]) &&
        row["id"] == id && row.dig("original", "post") == id &&
        row["origin"].is_a?(String) && /\A[a-f0-9]{32}\z/.match?(row["origin"]) &&
        row["data"].is_a?(Hash) && row["data"][identity_fields.first] == id &&
        identity_fields.all? { |key| row["data"][key].is_a?(Integer) }
      @issue.call("hidden_file", HistoryRecord.id?(id) ? id : nil, "Missing or ambiguous accepted post history") unless valid
      valid
    end

    def candidate_rows(ids)
      # Keep the attachment join separate from the history text scan. The
      # identity columns below describe the current native post even for a
      # recycled SMF post whose original logical topic was different.
      identities = identity_fields.map { |key| "p.#{key}" }.join(",")
      if @phpbb
        legacy = @engine == "phpbb30"
        state = legacy ? "approved" : "visibility"
        select = "a.attach_id,a.post_msg_id,a.physical_filename,a.real_filename,a.filesize,0,a.is_orphan,a.topic_id,#{identities},p.post_#{state},t.topic_#{state}"
        context = "COALESCE(t.topic_moved_id=0 AND t.forum_id=p.forum_id AND (f.forum_id IS NOT NULL OR (t.topic_type=3 AND t.forum_id=0)),0)"
        joins = "LEFT JOIN {prefix}posts p ON p.post_id=a.post_msg_id LEFT JOIN {prefix}topics t ON t.topic_id=p.topic_id LEFT JOIN {prefix}forums f ON f.forum_id=p.forum_id"
        key, post, condition = "a.attach_id", "a.post_msg_id", "a.in_message=0"
      elsif @smf
        select = "a.id_attach,a.id_msg,a.file_hash,a.filename,a.size,a.id_folder,a.approved,a.id_member,#{identities},p.approved,t.approved"
        recycled = "0"
        if @db.table_names.include?("settings")
          board = @db.query("SELECT value FROM {prefix}settings WHERE variable='recycle_board'").rows
          number = Integer(board.first&.first, exception: false) if board.one?
          if number && HistoryRecord.id?(number)
            recycled = "COALESCE(p.id_board=#{number} AND (t.id_previous_board>0 OR t.id_previous_topic>0 OR p.icon='recycled'),0)"
          end
        end
        redirect = @engine == "smf21" ? " AND t.id_redirect_topic=0" : ""
        context = "COALESCE(t.id_board=p.id_board AND f.id_board IS NOT NULL AND first.id_topic=t.id_topic AND first.id_board=t.id_board AND first.icon<>'moved' AND p.icon<>'moved'#{redirect},0),#{recycled}"
        joins = "LEFT JOIN {prefix}messages p ON p.id_msg=a.id_msg LEFT JOIN {prefix}topics t ON t.id_topic=p.id_topic LEFT JOIN {prefix}boards f ON f.id_board=p.id_board LEFT JOIN {prefix}messages first ON first.id_msg=t.id_first_msg"
        key, post, condition = "a.id_attach", "a.id_msg", "a.attachment_type=0"
      else
        select = "a.aid,a.pid,a.attachname,a.filename,a.filesize,0,a.visible,a.uid,#{identities},p.visible,t.visible"
        context = "COALESCE(t.fid=p.fid AND f.type='f' AND f.linkto='' AND t.closed NOT LIKE 'moved|%',0)"
        joins = "LEFT JOIN {prefix}posts p ON p.pid=a.pid LEFT JOIN {prefix}threads t ON t.tid=p.tid LEFT JOIN {prefix}forums f ON f.fid=p.fid"
        key, post, condition = "a.aid", "a.pid", "1=1"
      end
      @downloads ||= FileDownloads.new(@db, @engine)
      metadata = source_columns.map { |_, column| ",a.#{column}" }.join
      last = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT #{select},#{context},#{@downloads.select_column(joined: true)}#{metadata} FROM {prefix}attachments a #{joins}
          WHERE #{post} IN (#{ids.join(',')}) AND #{key}>#{last} AND #{condition}
          ORDER BY #{key} LIMIT #{BATCH}
        SQL
        break if rows.empty?
        rows.each { |row| yield row }
        last = Integer(rows.last.first)
      end
    end

    def index_candidate(media, parents, values)
      id, post, physical, native_name, size, folder, flag, extra = values.take(8)
      identity = values[8, 5]
      post_state, topic_state, context = values[13, 3]
      recycled = values[16] if @smf
      downloads_at = @smf ? 17 : 16
      # Protect the inode even if its attachment flags, author, size or display
      # name are invalid. An alias still cannot turn those bytes into public
      # media as a side effect of the ordinary read.
      path = media.hidden_attachment_path(id, physical, name: native_name, folder: folder)
      @paths.add(path.cleanpath)
      signature = media.hidden_file_signature(path)
      @inodes[signature.first(2)] = 0
      parent = parents.fetch(post)
      kind = held_kind(post_state, topic_state, recycled)
      unless HistoryRecord.id?(id) && context == 1 && kind == parent["kind"] &&
          identity == identity_fields.map { |column| parent["data"][column] } && valid_attachment?(flag, extra, identity)
        raise Invalid, "Ambiguous historical attachment parent or state"
      end
      name = native_name.is_a?(String) && native_name.valid_encoding? ? native_name : nil
      name = CGI.unescapeHTML(name) if name && (@phpbb || @smf)
      unless name && name.valid_encoding? && (name.encoding == Encoding::UTF_8 || name.ascii_only?) &&
          name.bytesize.between?(1, MAX_NAME) && !name.include?("\0")
        raise Invalid, "Invalid historical attachment name"
      end
      unless size.is_a?(Integer) && size.between?(1, NativeMedia::MAX_ATTACHMENT_BYTES) && signature[3] == size
        raise Invalid, "Historical attachment size does not match or exceeds limit"
      end
      original = source_metadata(id, name, values.drop(downloads_at + 1)) if @source_files
      @files << FileRecord.new(id, parent, name, path, signature, values[downloads_at], original)
    rescue Invalid, SystemCallError, ArgumentError
      @issue.call("hidden_file", id, "Historical attachment unavailable, invalid or ambiguous; omitted")
    end

    def source_columns
      return [] unless @source_files
      @source_columns ||= begin
        available = @db.query("SHOW COLUMNS FROM {prefix}attachments").rows.map(&:first)
        candidates = if @phpbb
          { "uploaded" => "filetime", "comment" => "attach_comment" }
        elsif @smf
          {}
        else
          { "uploaded" => "dateuploaded" }
        end
        candidates.select { |_, column| available.include?(column) }.to_a
      end
    end

    def source_metadata(id, name, values)
      source = { "filename" => name }
      source_columns.zip(values).each do |(field, _), value|
        begin
          value = CGI.unescapeHTML(value) if field == "comment" && value.is_a?(String) && value.valid_encoding?
          source.merge!(SourceFile.validate!({ field => value }))
        rescue Invalid, ArgumentError
          @issue.call("hidden_file", id, "Invalid original file metadata omitted from historical attachment")
        end
      end
      source
    end

    def held_kind(post_state, topic_state, recycled)
      if @phpbb
        hidden = @engine == "phpbb30" ? [0] : [0, 2, 3]
        return unless (hidden + [1]).include?(post_state) && (hidden + [1]).include?(topic_state)
        state = post_state == 1 ? topic_state : post_state
        return "removed" if state == 2
        "pending" if hidden.include?(state)
      elsif @smf
        return unless [0, 1].include?(post_state) && [0, 1].include?(topic_state)
        return "removed" if recycled == 1
        "pending" if post_state == 0 || topic_state == 0
      else
        return unless [-1, 0, 1].include?(post_state) && [-1, 0, 1].include?(topic_state)
        return "removed" if post_state == -1 || topic_state == -1
        "pending" if post_state == 0 || topic_state == 0
      end
    end

    def valid_attachment?(flag, extra, identity)
      if @phpbb
        flag == 0 && extra == identity[1] # not orphaned; exact native topic
      elsif @smf
        [0, 1].include?(flag) && extra == 0 # post file, not an avatar
      else
        # MyBB attaches files by pid, not uploader uid. Moderators may edit
        # another author's post, so do not equate uid with the post author.
        [0, 1].include?(flag) && extra.is_a?(Integer) && extra >= 0
      end
    end
  end
end
