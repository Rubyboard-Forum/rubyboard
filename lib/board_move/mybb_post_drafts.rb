require_relative "mybb_mail"
require_relative "post_draft"

module BoardMove
  # In MyBB a saved reply is a private post on a published thread. A saved
  # new topic additionally has a private thread header whose firstpost points
  # at the writer's only post. Never infer ownership from a display name.
  class MybbPostDrafts < MybbMail
    SOURCE_COLUMNS = {
      "posts" => %w[pid tid fid uid subject dateline message visible],
      "threads" => %w[tid fid uid firstpost closed visible],
      "forums" => %w[fid type linkto allowmycode]
    }.freeze
    DESTINATION_COLUMNS = {
      "posts" => SOURCE_COLUMNS.fetch("posts") + %w[username includesig smilieoff],
      "threads" => SOURCE_COLUMNS.fetch("threads") + %w[subject username dateline notes lastposter lastposteruid lastpost views replies],
      "forums" => SOURCE_COLUMNS.fetch("forums") + %w[allowhtml],
      "users" => %w[uid username]
    }.freeze

    def read(members:, forums:, topics:, issue:)
      return enum_for(__method__, members: members, forums: forums, topics: topics, issue: issue) unless block_given?
      return unless available?(issue)

      cursor = 0
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT p.pid,p.uid,p.fid,p.tid,p.dateline,
            CASE WHEN OCTET_LENGTH(p.subject)<=4096 THEN p.subject END,
            CASE WHEN OCTET_LENGTH(p.message)<=500000 THEN p.message END,
            t.visible,t.uid,t.firstpost,t.fid,
            t.closed,f.allowmycode,
            (t.visible=-2 AND EXISTS(SELECT 1 FROM {prefix}posts other WHERE other.tid=p.tid AND other.pid<>p.pid)),
            first.pid
          FROM {prefix}posts p
          LEFT JOIN {prefix}threads t ON t.tid=p.tid
          LEFT JOIN {prefix}posts first ON first.pid=t.firstpost AND first.fid=t.fid AND first.tid=t.tid AND first.visible=1
          LEFT JOIN {prefix}forums f ON f.fid=p.fid AND f.type='f' AND f.linkto=''
          WHERE p.visible=-2 AND p.pid>#{cursor} ORDER BY p.pid LIMIT 20
        SQL
        rows.each do |id, owner, forum, topic, time, subject, body, state, author, first, parent, closed, mycode, extra, published|
          new_topic = state == -2 && first == id && owner == author && extra == 0
          reply = state == 1 && topics.include?(topic) && published
          unless members.include?(owner) && forums.include?(forum) && forum == parent && !mycode.nil? &&
              !closed.to_s.start_with?("moved|") && (new_topic || reply)
            omit(issue, id, "draft owner or destination is missing or inconsistent")
            next
          end
          row = { "id" => id, "member" => owner, "forum" => forum, "topic" => new_topic ? 0 : topic,
            "time" => time, "subject" => subject, "body" => body, "markup" => mycode == 0 ? "plain" : "bbcode" }
          next unless valid?(row, issue)
          yield row
        end
        break if rows.size < 20
        cursor = Integer(rows.last.first)
      end
    end

    # NativeTarget owns the surrounding transaction and package approval.
    # No public posting callbacks, counters, subscriptions or search hooks.
    def write(row, issue:)
      return unless valid?(row, issue)
      id, member, forum, topic, time, subject, body = row.fetch_values("id", "member", "forum", "topic", "time", "subject", "body")
      return unless available?(issue, id)
      unless transactional?
        return omit(issue, id, "MyBB draft storage requires transactional tables")
      end
      username, mycode = @db.query(<<~SQL).rows.first
        SELECT u.username,f.allowmycode FROM {prefix}users u JOIN {prefix}forums f ON f.fid=#{forum}
        WHERE u.uid=#{member} AND f.type='f' AND f.linkto='' AND f.allowhtml=0 FOR UPDATE
      SQL
      if !username || (topic.positive? && !live_topic?(topic, forum, time))
        return omit(issue, id, "MyBB draft owner or posting destination unavailable")
      end
      if !fits_text?("subject", subject, table: "posts") || !fits_text?("message", body, table: "posts") ||
          (topic.zero? && !fits_text?("subject", subject, table: "threads"))
        return omit(issue, id, "draft exceeds MyBB text or character set limits")
      end
      if row["markup"] != (mycode == 0 ? "plain" : "bbcode")
        issue.call("draft", id, "MyBB uses the destination forum's formatter; original editor text retained")
      end
      if %w[question options days].any? { |key| !row[key].to_s.empty? }
        issue.call("draft", id, "MyBB cannot retain poll fields in a draft; original editor text retained")
      end
      if body.strip.empty? || (topic.zero? && subject.strip.empty?) ||
          subject.length > (topic.positive? && subject.start_with?("RE: ") ? 89 : 85)
        issue.call("draft", id, "draft preserved but requires editing before submitting through MyBB")
      end

      common = { uid: member, username: username, subject: subject, fid: forum, dateline: time, visible: -2 }
      if topic.zero?
        thread = @db.insert("threads", **common, notes: "", lastposter: username, lastposteruid: member,
          lastpost: time, replies: 0, views: 0)
      end
      pid = @db.insert("posts", **common, tid: thread || topic, message: body, includesig: 0, smilieoff: 1)
      @db.update("threads", "tid", thread, firstpost: pid) if thread
      pid
    end

    private

    def valid?(row, issue)
      PostDraft.validate!(row)
    rescue Invalid
      omit(issue, row.is_a?(Hash) && PostDraft.positive?(row["id"]) ? row["id"] : nil, "invalid forum draft")
    end

    def available?(issue, id = nil)
      @draft_columns ||= {}
      required = id ? DESTINATION_COLUMNS : SOURCE_COLUMNS
      supported = required.all? do |table, fields|
        actual = @draft_columns[table] ||= @db.query(<<~SQL).rows.to_h
          SELECT column_name,column_type FROM information_schema.columns
          WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
        SQL
        (fields - actual.keys).empty? && !actual["visible"].to_s.include?("unsigned")
      end
      supported || omit(issue, id, "unsupported MyBB draft schema")
    end

    def transactional?
      @transactional ||= @db.require_transactional!(%w[users forums threads posts])
    rescue Invalid
      false
    end

    # MyBB's stock rebuild chooses the earliest post, even when it is a
    # draft. An older reply could change the public thread's author.
    def live_topic?(topic, forum, time)
      @db.query(<<~SQL).rows.any?
        SELECT 1 FROM {prefix}threads t JOIN {prefix}posts p ON p.pid=t.firstpost AND p.tid=t.tid AND p.fid=t.fid
        WHERE t.tid=#{topic} AND t.fid=#{forum} AND t.visible=1 AND t.closed NOT LIKE 'moved|%'
        AND p.visible=1 AND p.dateline<=#{time} FOR UPDATE
      SQL
    end

    def omit(issue, id, reason)
      issue.call("draft", id, "#{reason}; draft omitted")
      nil
    end
  end
end
