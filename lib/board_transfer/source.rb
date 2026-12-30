require "cgi"
require_relative "topic_views"

module BoardTransfer
  class Source
    def initialize(db, engine)
      @db, @engine = db, engine
    end

    def read(path, ids: nil, &extras)
      BoardTransfer.new_file(path) do |file|
        @writer = Writer.new(file, @engine)
        @db.snapshot do
          @topic_views = TopicViews.new(@db, @engine)
          @recycle_board = smf_recycle_board if @engine.start_with?("smf")
          selected = @db.query(forums_sql).rows
          if ids
            selected.select! { |id, _| ids.include?(id) }
            raise Invalid, "Missing source forum" unless selected.size == ids.uniq.size
          end
          selected.each do |id, name|
            @writer.add("forum", id: id, name: forum_text(name))
            # Keep the board's place in the tree. Recycled posts can still
            # have the approved bit set, so never select them as discussions.
            read_forum(id) unless id == @recycle_board
          end
          extras&.call
          @writer.finish
        end
      end
    end

    private

    def smf_recycle_board
      return unless @db.table_names.include?("settings")
      rows = @db.query("SELECT variable,value FROM {prefix}settings WHERE variable IN ('recycle_board','recycle_enable')").rows
      settings = rows.to_h
      board = settings["recycle_board"].to_s
      return if ["", "0"].include?(board) && ["", "0"].include?(settings["recycle_enable"].to_s)
      raise Invalid, "Invalid SMF recycle board setting" unless /\A[1-9]\d{0,9}\z/.match?(board)
      board.to_i
    end

    def forums_sql
      case @engine
      when "mybb18" then "SELECT fid,name FROM {prefix}forums WHERE type='f' AND linkto='' ORDER BY fid"
      when "smf11" then "SELECT ID_BOARD,name FROM {prefix}boards ORDER BY ID_BOARD"
      when "smf20", "smf21" then "SELECT id_board,name FROM {prefix}boards WHERE redirect='' ORDER BY id_board"
      else "SELECT forum_id,forum_name FROM {prefix}forums WHERE forum_type=1 ORDER BY forum_id"
      end
    end

    def included(topic, post, forum); end
    def post_content(_id, text) = BoardTransfer.post_text(text)

    def read_forum(id, source_id: id)
      topic = post = 0
      topic_title = nil
      loop do
        rows = @db.query(discussions(Integer(source_id), topic, post)).rows
        break if rows.empty?
        totals = @topic_views.read(rows.map(&:first).uniq - [topic])
        rows.each do |tid, title, pinned, locked, pid, author, name, time, body, uid, subject|
          included(tid, pid, id)
          if topic != tid
            topic_title = decode(title)
            @writer.add("topic", id: tid, title: topic_title, views: totals.fetch(tid), pinned: pinned.to_i > 0, locked: locked.to_i > 0)
          end
          guest = author.to_i.zero? || (@engine.start_with?("phpbb") && author == 1)
          content = post_content(pid, plain_text(body, uid))
          unless subject.nil?
            decoded = decode(subject)
            content[:subject] = decoded unless decoded == topic_title
          end
          @writer.add("post", id: pid, author: guest ? 0 : author, time: time,
            name: name.to_s.strip.empty? ? "Guest" : decode(name), **content)
          topic, post = Integer(tid), Integer(pid)
        end
      end
    end

    # Page by both keys. A LIMIT may fall halfway through a thread.
    def discussions(forum, tid, pid)
      case @engine
      when "mybb18"
        sql = <<~SQL
          SELECT t.tid,t.subject,t.sticky,t.closed='1',p.pid,p.uid,COALESCE(u.username,p.username),p.dateline,p.message,'',p.subject
          FROM {prefix}threads t JOIN {prefix}posts p ON t.tid=p.tid AND p.fid=t.fid
          LEFT JOIN {prefix}users u ON p.uid=u.uid
          WHERE t.fid=#{forum} AND t.visible=1 AND p.visible=1 AND t.closed NOT LIKE 'moved|%'
        SQL
        keys = "t.tid,p.pid"
      when "smf11"
        sql = <<~SQL
          SELECT t.ID_TOPIC,first.subject,t.isSticky,t.locked,p.ID_MSG,p.ID_MEMBER,COALESCE(u.realName,p.posterName),p.posterTime,p.body,'',p.subject
          FROM {prefix}topics t JOIN {prefix}messages p ON t.ID_TOPIC=p.ID_TOPIC AND p.ID_BOARD=t.ID_BOARD
          JOIN {prefix}messages first ON first.ID_MSG=t.ID_FIRST_MSG AND first.ID_TOPIC=t.ID_TOPIC AND first.ID_BOARD=t.ID_BOARD
          LEFT JOIN {prefix}members u ON p.ID_MEMBER=u.ID_MEMBER
          WHERE t.ID_BOARD=#{forum} AND first.icon<>'moved'
        SQL
        keys = "t.ID_TOPIC,p.ID_MSG"
      when "smf20", "smf21"
        redirect_check = @engine == "smf20" ? "first.icon<>'moved'" : "t.id_redirect_topic=0"
        sql = <<~SQL
          SELECT t.id_topic,first.subject,t.is_sticky,t.locked,p.id_msg,p.id_member,COALESCE(u.real_name,p.poster_name),p.poster_time,p.body,'',p.subject
          FROM {prefix}topics t JOIN {prefix}messages p ON t.id_topic=p.id_topic AND p.id_board=t.id_board
          JOIN {prefix}messages first ON first.id_msg=t.id_first_msg AND first.id_topic=t.id_topic AND first.id_board=t.id_board AND first.approved=1
          LEFT JOIN {prefix}members u ON p.id_member=u.id_member
          WHERE t.id_board=#{forum} AND t.approved=1 AND p.approved=1 AND #{redirect_check}
        SQL
        keys = "t.id_topic,p.id_msg"
      else
        state = @engine == "phpbb30" ? "approved" : "visibility"
        sql = <<~SQL
          SELECT t.topic_id,t.topic_title,t.topic_type,t.topic_status,p.post_id,p.poster_id,
                 IF(p.poster_id=1,p.post_username,COALESCE(u.username,p.post_username)),p.post_time,p.post_text,p.bbcode_uid,p.post_subject
          FROM {prefix}topics t JOIN {prefix}posts p ON t.topic_id=p.topic_id AND p.forum_id=t.forum_id
          LEFT JOIN {prefix}users u ON p.poster_id=u.user_id
          WHERE t.forum_id=#{forum} AND t.topic_#{state}=1 AND p.post_#{state}=1 AND t.topic_moved_id=0
            #{'AND t.topic_type=3' if forum.zero?}
        SQL
        keys = "t.topic_id,p.post_id"
      end
      "#{sql} AND (#{keys}) > (#{tid},#{pid}) ORDER BY #{keys} LIMIT 250"
    end

    def forum_text(text)
      # MyBB's forum list protects ampersands except in numeric entities.
      return decode(text) unless @engine == "mybb18"
      text.gsub(/&#(?:34|38|39|60|62);/) { |entity| CGI.unescapeHTML(entity) }
    end

    def decode(text)
      @engine == "mybb18" ? text : CGI.unescapeHTML(text)
    end

    def plain_text(body, uid)
      return body if @engine == "mybb18"
      text = body.gsub(/<br\s*\/?>\n?/i, "\n")
      if @engine.start_with?("phpbb")
        # s9e stores author-entered delimiters inside <s> and <e>. Keep
        # their text, discard wrappers and never execute or render source HTML.
        text = text.gsub(/<[^<>]*>/, "")
        text = text.gsub(":#{uid}]", "]") if uid && !uid.empty?
      end
      decode(text)
    end
  end
end
