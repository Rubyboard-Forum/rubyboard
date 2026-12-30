require "json"
require "strscan"

module BoardMove
  # Read-only, private historical evidence. MyBB's stock moderator log has
  # no primary key, warnings/reports have IDs, and posts retain only their
  # latest edit metadata. None of these records authorizes live enforcement.
  class MybbHistory
    MAX_ROW_BYTES = 512 * 1024
    MAX_TEXT_BYTES = 256 * 1024
    MAX_ID = 4_294_967_295
    MAX_IDS = 8192
    MOD_COLUMNS = %w[uid dateline fid tid pid action data].freeze
    WARNING_COLUMNS = %w[wid uid tid pid title points dateline issuedby expires expired daterevoked revokedby revokereason notes].freeze
    REPORT_COLUMNS = %w[rid id id2 id3 uid reportstatus reasonid reason type reports reporters dateline lastreport].freeze
    POST_COLUMNS = %w[pid tid fid uid username dateline subject message visible edituid edittime editreason].freeze

    # MyBB's own safe serializer uses PHP's primitive representations. Parse
    # only a bounded literal grammar. Raw serialized content, objects,
    # references, arbitrary nesting and unknown metadata never enter a package.
    class LiteralArrays
      def self.log(value)
        return [{}, false] if value.nil? || value == ""
        scanner = scanner_for(value)
        return unless scanner&.scan(/a:(\d{1,3}):\{/)
        size = scanner[1].to_i
        return if size > 100
        result, keys = {}, {}
        unknown = false
        size.times do
          key = string(scanner)
          return unless key && !keys.key?(key)
          keys[key] = true
          if key == "pids"
            source = ids(scanner)
            return unless source
            result["post_ids"] = source.join(",")
          elsif %w[uid aid].include?(key)
            id = numeric(scanner)
            return unless id
            result[key == "uid" ? "target_uid" : "announcement_id"] = id
          elsif %w[username subject thread_subject].include?(key)
            text = string(scanner)
            return unless text
            name = { "username" => "target_username", "subject" => "announcement_subject", "thread_subject" => "thread_subject" }.fetch(key)
            result[name] = text
          else
            # Primitive unknown data can be skipped without exposing it. An
            # unknown structure invalidates this payload; known columns still
            # survive independently of it.
            return unless skip_scalar(scanner)
            unknown = true
          end
        end
        [result, unknown] if scanner.scan(/\}/) && scanner.eos?
      end

      def self.reporters(value)
        return [] if value.nil? || value == ""
        scanner = scanner_for(value)
        return unless scanner
        result = ids(scanner)
        result if result && scanner.eos?
      end

      def self.scanner_for(value)
        StringScanner.new(value.b) if value.is_a?(String) && value.valid_encoding? && value.bytesize <= MAX_TEXT_BYTES
      end

      def self.string(scanner)
        return unless scanner.scan(/s:(\d{1,7}):"/)
        length = scanner[1].to_i
        return if length > MAX_TEXT_BYTES || scanner.pos + length > scanner.string.bytesize
        value = scanner.string.byteslice(scanner.pos, length).force_encoding(Encoding::UTF_8)
        scanner.pos += length
        value if scanner.scan(/";/) && value.valid_encoding? && !value.include?("\0")
      end

      def self.numeric(scanner)
        if scanner.scan(/i:(\d{1,10});/)
          value = scanner[1].to_i
        else
          text = string(scanner)
          return unless text && /\A\d{1,10}\z/.match?(text)
          value = text.to_i
        end
        value if value.between?(1, MAX_ID)
      end

      def self.ids(scanner)
        return unless scanner.scan(/a:(\d{1,4}):\{/)
        count = scanner[1].to_i
        return if count > MAX_IDS
        result = []
        count.times do |index|
          return unless scanner.scan(/i:(\d{1,4});/) && scanner[1].to_i == index
          id = numeric(scanner)
          return unless id
          result << id
        end
        result if scanner.scan(/\}/)
      end

      def self.skip_scalar(scanner)
        scanner.scan(/(?:i:-?\d{1,20};|b:[01];|N;)/) || string(scanner)
      end
    end

    def initialize(db, engine)
      raise Invalid, "Unsupported MyBB history profile" unless engine == "mybb18"
      @db, @columns = db, {}
    end

    def read(issue:)
      moderators(issue) { |row| yield row }
      warnings(issue) { |row| yield row }
      reports(issue) { |row| yield row }
      held_posts(issue) { |row| yield row }
    end

    private

    def table_columns(table)
      @columns[table] ||= @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.flatten
    end

    def table_has?(table, columns)
      @db.table_names.include?(table) && (columns - table_columns(table)).empty?
    end

    def available?(table, columns, issue)
      return false unless @db.table_names.include?(table)
      return true if table_has?(table, columns)
      issue.call("history", nil, "native MyBB #{table} schema incomplete; records omitted")
      false
    end

    def moderators(issue)
      return unless available?("moderatorlog", MOD_COLUMNS, issue)
      offset = 0
      loop do
        # Native rows have no primary ID. Order the retained non-IP columns
        # deterministically and assign individual sequential identities,
        # including genuinely duplicated rows. Digests are used only to
        # avoid TEXT collation/max_sort_length ties; never exported.
        rows = @db.query(<<~SQL).rows
          SELECT uid,dateline,fid,tid,pid,action,data FROM {prefix}moderatorlog
          ORDER BY dateline,uid,fid,tid,pid,SHA2(BINARY action,256),SHA2(BINARY data,256) LIMIT 250 OFFSET #{offset}
        SQL
        rows.each_with_index do |values, index|
          id = offset + index + 1
          uid, stamp, fid, tid, pid, action, packed = values
          data = { "native_sequence" => id, "uid" => uid, "dateline" => stamp, "fid" => fid, "tid" => tid, "pid" => pid,
            "action" => text(action, id, issue) }
          parsed = LiteralArrays.log(packed)
          if parsed
            extra, unknown = parsed
            data.merge!(extra)
            issue.call("history", id, "unknown MyBB moderator metadata omitted") if unknown
          else
            issue.call("history", id, "unsupported MyBB moderator metadata omitted")
          end
          row = record("moderation", "moderatorlog", id, stamp, data, actor: uid, member: data["target_uid"], forum: fid, topic: tid, post: pid)
          emit(row, issue) { |entry| yield entry }
        end
        break if rows.size < 250
        offset += rows.size
      end
    end

    def warnings(issue)
      return unless available?("warnings", WARNING_COLUMNS, issue)
      has_types = table_has?("warningtypes", %w[tid title])
      has_posts = table_has?("posts", %w[pid tid fid])
      selected = WARNING_COLUMNS.map { |field| "w.`#{field}`" }.join(",")
      join = has_types ? "LEFT JOIN {prefix}warningtypes t ON t.tid=w.tid" : ""
      join += " LEFT JOIN {prefix}posts p ON p.pid=w.pid" if has_posts
      title_column = has_types ? "t.title" : "NULL"
      post_columns = has_posts ? "p.tid,p.fid" : "NULL,NULL"
      keyed_batches("SELECT #{selected},#{title_column},#{post_columns} FROM {prefix}warnings w #{join}", "w.wid") do |values|
        source = WARNING_COLUMNS.zip(values.first(WARNING_COLUMNS.size)).to_h
        id = source["wid"]
        next issue.call("history", nil, "invalid MyBB warning ID omitted") unless positive_id?(id)
        type_title, post_tid, post_fid = values.drop(WARNING_COLUMNS.size)
        %w[title revokereason notes].each { |field| source[field] = text(source[field], id, issue) }
        source["type_title"] = text(type_title, id, issue) unless type_title.nil?
        source["post_tid"] = post_tid unless post_tid.nil?
        source["post_fid"] = post_fid unless post_fid.nil?
        if positive_id?(source["tid"]) && type_title.nil? && source["title"].to_s.empty?
          issue.call("history", id, "MyBB warning type label unavailable; original type ID retained")
        end
        row = record("warning", "warnings", id, source["dateline"], source, actor: source["issuedby"], member: source["uid"],
          forum: post_fid, topic: post_tid, post: source["pid"])
        emit(row, issue) { |entry| yield entry }
      end
    end

    def reports(issue)
      return unless available?("reportedcontent", REPORT_COLUMNS, issue)
      has_reasons = table_has?("reportreasons", %w[rid title])
      has_posts = table_has?("posts", %w[pid uid])
      selected = REPORT_COLUMNS.map { |field| "r.`#{field}`" }.join(",")
      join = has_reasons ? "LEFT JOIN {prefix}reportreasons t ON t.rid=r.reasonid" : ""
      join += " LEFT JOIN {prefix}posts p ON p.pid=r.id" if has_posts
      title_column = has_reasons ? "t.title" : "NULL"
      author_column = has_posts ? "p.uid" : "NULL"
      # Non-post reports (including plugin report types) are out of scope.
      # Count these without reading their private text or extra metadata.
      excluded = @db.query("SELECT COUNT(*) FROM {prefix}reportedcontent WHERE BINARY type NOT IN ('post','') OR type IS NULL").rows.dig(0, 0)
      issue.call("history", nil, "#{excluded} non-post MyBB reports excluded") if excluded.to_i.positive?
      keyed_batches("SELECT #{selected},#{title_column},#{author_column} FROM {prefix}reportedcontent r #{join}", "r.rid", condition: "BINARY r.type IN ('post','')") do |values|
        source = REPORT_COLUMNS.zip(values.first(REPORT_COLUMNS.size)).to_h
        id = source["rid"]
        next issue.call("history", nil, "invalid MyBB report ID omitted") unless positive_id?(id)
        reason_title, post_uid = values.drop(REPORT_COLUMNS.size)
        source["reason"] = text(source["reason"], id, issue)
        source["reason_title"] = text(reason_title, id, issue) unless reason_title.nil?
        source["post_uid"] = post_uid unless post_uid.nil?
        reporters = LiteralArrays.reporters(source.delete("reporters"))
        if reporters
          source["reporter_ids"] = reporters.join(",") unless reporters.empty?
          if reporters.uniq.size != reporters.size || (source["reports"].is_a?(Integer) && reporters.size != source["reports"])
            issue.call("history", id, "MyBB report count and named reporters differ; original count and IDs retained")
          end
        else
          issue.call("history", id, "unsupported MyBB reporter metadata omitted")
        end
        if positive_id?(source["reasonid"]) && reason_title.nil?
          issue.call("history", id, "MyBB report reason label unavailable; original reason ID retained")
        end
        row = record("report", "reportedcontent", id, source["dateline"], source, actor: source["uid"], member: post_uid,
          forum: source["id3"], topic: source["id2"], post: source["id"])
        emit(row, issue) { |entry| yield entry }
      end
    end

    def held_posts(issue)
      return unless available?("posts", %w[pid tid fid visible message], issue)
      unless table_has?("threads", %w[tid fid]) && table_has?("forums", ["fid"])
        issue.call("history", nil, "MyBB held-post context unavailable; text omitted")
        return
      end
      thread_state = table_columns("threads").include?("visible")
      moved_state = table_columns("threads").include?("closed")
      forum_type = table_columns("forums").include?("type")
      forum_link = table_columns("forums").include?("linkto")
      # Only use inherited topic state when the complete stock context can be
      # distinguished from moved placeholders and non-discussion forums.
      inherited = thread_state && moved_state && forum_type && forum_link
      issue.call("history", nil, "MyBB held-post context incomplete; only explicit post states considered") unless inherited
      candidate = inherited ? "(p.visible IN (-1,0) OR t.visible IN (-1,0))" : "p.visible IN (-1,0)"
      checks = ["t.tid IS NOT NULL", "f.fid IS NOT NULL", "p.fid=t.fid", "p.visible IN (-1,0,1)"]
      checks << "t.visible IN (-1,0,1)" if thread_state
      checks << "t.closed NOT LIKE 'moved|%'" if moved_state
      checks << "f.type='f'" if forum_type
      checks << "f.linkto=''" if forum_link
      eligible = checks.join(" AND ")
      join = "FROM {prefix}posts p LEFT JOIN {prefix}threads t ON t.tid=p.tid LEFT JOIN {prefix}forums f ON f.fid=p.fid"
      excluded = @db.query("SELECT COUNT(*) #{join} WHERE #{candidate} AND COALESCE((#{eligible}),0)=0").rows.dig(0, 0)
      issue.call("history", nil, "#{excluded} MyBB held posts have orphaned, moved or ambiguous context; text omitted") if excluded.to_i.positive?
      selected = POST_COLUMNS.map { |field| table_columns("posts").include?(field) ? "p.`#{field}`" : "NULL" }.join(",")
      current_thread_state = thread_state ? "t.visible" : "NULL"
      keyed_batches("SELECT #{selected},#{current_thread_state} #{join}", "p.pid", condition: "#{candidate} AND #{eligible}") do |values|
        source = POST_COLUMNS.zip(values.first(POST_COLUMNS.size)).to_h
        id = source["pid"]
        next issue.call("history", nil, "invalid MyBB held-post ID omitted") unless positive_id?(id)
        visible = source["visible"]
        thread_visible = values.last
        source["thread_visible"] = thread_visible unless thread_visible.nil?
        %w[username subject message editreason].each { |field| source[field] = text(source[field], id, issue) }
        kind = visible == -1 || (inherited && thread_visible == -1) ? "removed" : "pending"
        row = record(kind, "posts", id, source["dateline"], source, member: source["uid"], forum: source["fid"], topic: source["tid"], post: id)
        emit(row, issue) { |entry| yield entry }
      end
    end

    def keyed_batches(query, key, condition: "1=1")
      last = nil
      loop do
        after = last ? "AND #{key}>#{last}" : ""
        rows = @db.query("#{query} WHERE #{condition} #{after} ORDER BY #{key} LIMIT 250").rows
        rows.each { |values| yield values }
        break if rows.size < 250
        last = rows.last.first
      end
    end

    def text(value, id, issue)
      return value if value.nil? || (value.is_a?(String) && value.valid_encoding? && value.bytesize <= MAX_TEXT_BYTES && !value.include?("\0"))
      issue.call("history", id, "invalid or oversized MyBB historical text omitted")
      nil
    end

    def positive_id?(value) = value.is_a?(Integer) && value.between?(1, MAX_ID)

    def record(kind, table, id, time, data, **references)
      stamp = time.is_a?(Integer) && time.between?(0, MAX_ID) ? time : 0
      row = { "kind" => kind, "table" => table, "id" => id, "time" => stamp, "data" => data }
      references.each { |key, value| row[key.to_s] = value if positive_id?(value) }
      row
    end

    def emit(row, issue)
      if JSON.generate(row).bytesize > MAX_ROW_BYTES
        issue.call("history", row["id"], "oversized MyBB historical record omitted")
      else
        yield row
      end
    end
  end
end
