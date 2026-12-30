module BoardMove
  # Old links carry no forum access. Only the destination topic, already
  # selected by the discussion exporter, can supply content or permissions.
  class NativeRedirects
    PAGE = 250
    UNAVAILABLE = "Cannot verify the native moved-topic records"
    INVALID = "Invalid or conflicting moved-topic placeholder omitted"
    HIDDEN = "Hidden or unavailable moved-topic placeholder omitted"
    TEMPORARY = "Temporary or expired moved-topic placeholder omitted"
    UNRESOLVED = "Circular, missing or excluded moved-topic destination omitted"

    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @columns = {}
    end

    def export(package, topics:)
      # SMF 2.0 MoveTopic.php inserts a normal post with the moved icon.
      # Its editable body is not an authoritative destination identifier.
      return if @engine == "smf20"
      statement = case @engine
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33" then phpbb
      when "mybb18" then mybb
      when "smf21" then smf
      else raise BoardTransfer::Invalid, "Unknown moved-topic profile"
      end
      return warn(0, UNAVAILABLE) unless statement

      # Store only shadow IDs and integer edges, never the ordinary topic
      # rows. A false value marks an already reported, unusable edge.
      links = {}
      cursor = 0
      loop do
        rows = @db.query(format(statement, cursor: cursor, limit: PAGE)).rows
        rows.each do |old, raw, visible, expiry|
          target = destination(raw)
          reason = if !valid_id?(old) || !valid_id?(target) || old == target || topics.include?(old) || links.key?(old)
            INVALID
          elsif visible != 1
            HIDDEN
          elsif expiry != 0
            # A permanent alias must not extend an expiring redirect.
            TEMPORARY
          end
          warn(old, reason) if reason
          links[old] = reason ? false : target
        end
        break if rows.size < PAGE
        cursor = rows.last.first
      end

      links.each_key do |old|
        next if links[old] == false
        final = resolve(links, old, topics)
        if final
          package.add("topic_alias", old_id: old, topic: final)
        else
          warn(old, UNRESOLVED)
        end
      end
      nil
    end

    private

    def warn(id, reason) = @issue.call("topic_alias", id, reason)
    def valid_id?(id) = id.is_a?(Integer) && id.between?(1, 2**32 - 1)

    def destination(raw)
      return raw unless @engine == "mybb18"
      return unless raw.is_a?(String) && raw.ascii_only?
      match = /\Amoved\|([1-9]\d{0,9})\z/.match(raw)
      match[1].to_i if match
    end

    # Path compression keeps a long chain linear. A visited edge becomes
    # nil during this walk, so a cycle terminates without recursion.
    def resolve(links, old, topics)
      path = []
      cursor = old
      while (target = links[cursor])
        path << cursor
        links[cursor] = nil
        cursor = target
      end
      final = cursor if !links.key?(cursor) && topics.include?(cursor)
      path.each { |id| links[id] = final }
      final
    end

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h
        SELECT column_name,data_type FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
    end

    def present?(table, names) = (names - columns(table).keys).empty?

    # The keyset cursor and each directed edge must identify a single row.
    def keyed?(table, key)
      return false unless %w[mediumint int bigint smallint tinyint].include?(columns(table)[key])
      @db.query(<<~SQL).rows.any?
        SELECT index_name FROM information_schema.statistics
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND non_unique=0
        GROUP BY index_name HAVING COUNT(*)=1 AND MAX(column_name)='#{key}' LIMIT 1
      SQL
    end

    def phpbb
      state = @engine == "phpbb30" ? "topic_approved" : "topic_visibility"
      return unless keyed?("topics", "topic_id") && present?("topics", ["topic_moved_id", "forum_id", state]) &&
        keyed?("forums", "forum_id") && present?("forums", %w[forum_type])
      # ITEM_MOVED in includes/constants.php. The stock ACP creates a
      # shadow only for an approved topic in a postable forum.
      status = columns("topics").key?("topic_status")
      <<~SQL
        SELECT t.topic_id,t.topic_moved_id,
          (t.#{state}=1 AND f.forum_type=1 #{'AND t.topic_status=2' if status}),0
        FROM {prefix}topics t LEFT JOIN {prefix}forums f ON f.forum_id=t.forum_id
        WHERE t.topic_id>%{cursor} AND (t.topic_moved_id<>0 #{'OR t.topic_status=2' if status})
        ORDER BY t.topic_id LIMIT %{limit}
      SQL
    end

    def mybb
      return unless keyed?("threads", "tid") && present?("threads", %w[closed fid visible]) &&
        keyed?("forums", "fid") && present?("forums", %w[type linkto])
      expiry = columns("threads").key?("deletetime") ? "t.deletetime" : "0"
      active = "AND f.active=1" if columns("forums").key?("active")
      <<~SQL
        SELECT t.tid,CASE WHEN OCTET_LENGTH(t.closed)<=16 THEN t.closed END,
          (t.visible=1 AND f.type='f' AND f.linkto='' #{active}),#{expiry}
        FROM {prefix}threads t LEFT JOIN {prefix}forums f ON f.fid=t.fid
        WHERE t.tid>%{cursor} AND t.closed LIKE 'moved|%%'
        ORDER BY t.tid LIMIT %{limit}
      SQL
    end

    def smf
      return unless keyed?("topics", "id_topic") && present?("topics", %w[id_redirect_topic id_board id_first_msg approved]) &&
        keyed?("boards", "id_board") && present?("boards", %w[redirect]) &&
        keyed?("messages", "id_msg") && present?("messages", %w[id_topic id_board approved])
      expiry = columns("topics").key?("redirect_expires") ? "t.redirect_expires" : "0"
      recycle = recycle_board
      return unless recycle
      <<~SQL
        SELECT t.id_topic,t.id_redirect_topic,
          (t.approved=1 AND b.redirect='' AND b.id_board<>#{recycle} AND m.approved=1),#{expiry}
        FROM {prefix}topics t LEFT JOIN {prefix}boards b ON b.id_board=t.id_board
          LEFT JOIN {prefix}messages m ON m.id_msg=t.id_first_msg AND m.id_topic=t.id_topic AND m.id_board=t.id_board
        WHERE t.id_topic>%{cursor} AND t.id_redirect_topic<>0
        ORDER BY t.id_topic LIMIT %{limit}
      SQL
    end

    def recycle_board
      return 0 if columns("settings").empty?
      return unless present?("settings", %w[variable value])
      rows = @db.query(<<~SQL).rows
        SELECT variable,value FROM {prefix}settings WHERE variable IN ('recycle_board','recycle_enable') LIMIT 3
      SQL
      settings = rows.to_h
      return unless settings.size == rows.size
      board = settings["recycle_board"].to_s
      return 0 if ["", "0"].include?(board) && ["", "0"].include?(settings["recycle_enable"].to_s)
      board.to_i if /\A[1-9]\d{0,9}\z/.match?(board)
    end
  end
end
