require "cgi"
require_relative "topic_views"
require_relative "post_subjects"
require_relative "phpbb_post_checksum"

module BoardTransfer
  # Only writes to pre-created empty forums. The destination application's
  # own administrator sets up categories, permissions and user groups first.
  class Target
    attr_reader :approval

    def initialize(db, engine, mapping)
      @db, @engine, @mapping = db, engine, mapping
      raise Invalid, "Map each destination once" unless mapping.values.uniq.size == mapping.size
    end

    def write(path, apply: nil)
      reader = Reader.new(path)
      @topic = @topic_posts = @latest = nil
      @remaining = @mapping.dup
      @db.require_transactional!(tables)
      @db.snapshot(write: true, commit: !apply.nil?) do
        @topic_views = TopicViews.new(@db, @engine)
        @subjects = PostSubjects.new(@db, @engine)
        before_start
        counts = reader.each do |row|
          raise Invalid, "Export the file from RubyBoard first" unless reader.engine == "rubyboard"
          case row["type"]
          when "forum"
            finish_forum
            start_forum(row)
          when "topic"
            finish_topic
            @topic = row
          when "post"
            add_post(row)
          end
        end
        finish_forum
        raise Invalid, "Unused forum mapping" unless @remaining.empty?
        after_finish
        # INSERT rollback in InnoDB can advance sequence numbers. No
        # destination IDs are assumed to survive the rehearsal.
        @approval = Digest::SHA256.hexdigest(approval_input(reader).to_json)
        raise Invalid, "Input or destination changed" if apply && apply != @approval
        counts
      end
    end

    private

    def before_start; end

    def after_finish; end

    def approval_input(reader)
      [reader.digest, @engine, @db.identity, @mapping.sort]
    end

    def tables
      case @engine
      when "mybb18" then %w[forums threads posts]
      when "smf11", "smf20", "smf21" then %w[boards topics messages]
      else %w[forums topics posts]
      end
    end

    def start_forum(row)
      dest = @remaining.delete(row["id"])
      raise Invalid, "Map source forum #{row['id']} to an empty destination" unless dest.is_a?(Integer) && dest.positive?
      table, topics, posts = tables
      @forum = dest
      @key, condition = case @engine
      when "mybb18" then ["fid", "type='f' AND linkto='' AND allowhtml=0 AND allowmycode=0"]
      when "smf11" then ["ID_BOARD", "1=1"]
      when "smf20", "smf21" then ["id_board", "redirect=''"]
      else ["forum_id", "forum_type=1"]
      end
      @board_table = table
      exists = @db.query("SELECT #{@key} FROM {prefix}#{table} WHERE #{@key}=#{dest} AND #{condition} FOR UPDATE")
      raise Invalid, "Missing or unsafe forum #{dest}. Disable HTML and MyCode on MyBB." if exists.rows.empty?
      [topics, posts].each do |name|
        rows = @db.query("SELECT 1 FROM {prefix}#{name} WHERE #{@key}=#{dest} LIMIT 1 FOR UPDATE")
        raise Invalid, "Destination #{dest} is not empty" unless rows.rows.empty?
      end
      @forum_topics = @forum_posts = 0
      @latest = nil
    end

    def add_post(row)
      if @topic_posts.nil?
        if @engine.start_with?("smf") && row["subject"] && row["subject"] != @topic.fetch("title")
          raise Invalid, "SMF uses the first subject as the topic title. Reconcile post #{row['id']} with its topic title before exporting again"
        end
        @topic_posts = 0
        @first = row
        @topic_id = insert_topic
        @topic_views.check_destination!(@topic_id)
      end
      row["native_id"] = insert_post(row, @subjects.store(:post, subject(row), row.fetch("id")))
      row["thread"] = @topic_id
      @topic_posts += 1
      @forum_posts += 1
      @last = row
      if !@latest || row["time"] >= @latest["time"]
        @latest = row
        # MyBB update_forum_lastpost reads threads.subject. phpBB
        # caches the actual post subject, even when it is empty.
        @latest_title = @engine == "mybb18" ? @topic.fetch("title") : subject(row)
      end
    end

    def insert_topic
      views = @topic_views.fields(@topic.fetch("views", 0))
      pinned = @topic["pinned"] ? 1 : 0
      locked = @topic["locked"] ? 1 : 0
      case @engine
      when "mybb18"
        @db.insert("threads", fid: @forum, subject: title, uid: 0, username: name(@first),
          dateline: @first["time"], closed: locked, sticky: pinned, notes: "", visible: 1, **views)
      when "smf11"
        @db.insert("topics", ID_BOARD: @forum, isSticky: pinned, locked: locked, **views)
      when "smf20", "smf21"
        @db.insert("topics", id_board: @forum, is_sticky: pinned, locked: locked, approved: 1, **views)
      else
        state = @engine == "phpbb30" ? :topic_approved : :topic_visibility
        @db.insert("topics", forum_id: @forum, topic_title: title, topic_poster: 1, topic_time: @first["time"],
          topic_type: pinned, topic_status: locked, topic_first_poster_name: name(@first), state => 1, **views)
      end
    end

    def insert_post(row, stored_subject)
      body = row["body"]
      case @engine
      when "mybb18"
        @db.insert("posts", tid: @topic_id, fid: @forum, subject: stored_subject, uid: 0,
          username: name(row), dateline: row["time"], message: body, visible: 1, smilieoff: 1)
      when "smf11"
        id = @db.insert("messages", ID_TOPIC: @topic_id, ID_BOARD: @forum, posterTime: row["time"],
          ID_MEMBER: 0, posterName: name(row), posterEmail: "", posterIP: "", modifiedName: "",
          subject: stored_subject, body: smf_body(body), smileysEnabled: 0)
        @db.update("messages", "ID_MSG", id, ID_MSG_MODIFIED: id)
        id
      when "smf20", "smf21"
        id = @db.insert("messages", id_topic: @topic_id, id_board: @forum, poster_time: row["time"],
          id_member: 0, poster_name: name(row), subject: stored_subject, body: smf_body(body), smileys_enabled: 0, approved: 1)
        @db.update("messages", "id_msg", id, id_msg_modified: id)
        id
      else
        safe = CGI.escapeHTML(body)
        if %w[phpbb32 phpbb33].include?(@engine)
          raise Invalid, "Post contains XML control characters" if safe.match?(/[\x00-\x08\x0b\x0c\x0e-\x1f]/)
          safe = "<t>#{safe.gsub("\n", "<br/>\n")}</t>"
        end
        state = @engine == "phpbb30" ? :post_approved : :post_visibility
        @post_checksums ||= PhpbbPostChecksum.new(@db, @engine)
        @db.insert("posts", topic_id: @topic_id, forum_id: @forum, post_time: row["time"], poster_id: 1,
          post_username: name(row), post_subject: stored_subject, post_text: safe, enable_bbcode: 0,
          enable_smilies: 0, enable_magic_url: 0, enable_sig: 0, state => 1, **@post_checksums.fields(body))
      end
    end

    def smf_body(body)
      CGI.escapeHTML(body).gsub("[", "&#91;").gsub("]", "&#93;").gsub("\n", "<br>")
    end

    def name(row)
      @engine == "mybb18" ? row["name"] : CGI.escapeHTML(row["name"])
    end

    def title
      @subjects.store(:topic, @topic.fetch("title"), @topic.fetch("id"))
    end

    def subject(row) = row["subject"] || @topic.fetch("title")

    def finish_topic
      return unless @topic
      first, last = @first["native_id"], @last["native_id"]
      case @engine
      when "mybb18"
        @db.update("threads", "tid", @topic_id, firstpost: first, lastpost: @last["time"],
          lastposter: name(@last), replies: @topic_posts - 1)
      when "smf11"
        @db.update("topics", "ID_TOPIC", @topic_id, ID_FIRST_MSG: first, ID_LAST_MSG: last,
          numReplies: @topic_posts - 1)
      when "smf20", "smf21"
        @db.update("topics", "id_topic", @topic_id, id_first_msg: first, id_last_msg: last,
          num_replies: @topic_posts - 1)
      else
        totals = if @engine == "phpbb30"
          { topic_replies: @topic_posts - 1, topic_replies_real: @topic_posts - 1 }
        else
          { topic_posts_approved: @topic_posts }
        end
        @db.update("topics", "topic_id", @topic_id, topic_first_post_id: first, topic_last_post_id: last,
          topic_last_post_time: @last["time"], topic_last_post_subject: @subjects.store(:topic_last, subject(@last), @last.fetch("id")),
          topic_last_poster_id: 1, topic_last_poster_name: name(@last), **totals)
      end
      @forum_topics += 1
      @topic = @topic_posts = nil
    end

    def finish_forum
      finish_topic
      return unless @latest
      id = @latest["native_id"]
      fields = case @engine
      when "mybb18"
        { posts: @forum_posts, threads: @forum_topics, lastpost: @latest["time"],
          lastposter: name(@latest), lastposttid: @latest.fetch("thread"),
          lastpostsubject: @subjects.store(:forum_last, @latest_title, @latest.fetch("id")) }
      when "smf11"
        { numPosts: @forum_posts, numTopics: @forum_topics, ID_LAST_MSG: id, ID_MSG_UPDATED: id }
      when "smf20", "smf21"
        { num_posts: @forum_posts, num_topics: @forum_topics, id_last_msg: id, id_msg_updated: id }
      else
        counters = if @engine == "phpbb30"
          { forum_posts: @forum_posts, forum_topics: @forum_topics, forum_topics_real: @forum_topics }
        else
          { forum_posts_approved: @forum_posts, forum_topics_approved: @forum_topics }
        end
        counters.merge(forum_last_post_id: id, forum_last_post_time: @latest["time"],
          forum_last_poster_id: 1, forum_last_poster_name: name(@latest),
          forum_last_post_subject: @subjects.store(:forum_last, @latest_title, @latest.fetch("id")))
      end
      @db.update(@board_table, @key, @forum, fields)
    end
  end
end
