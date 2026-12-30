require "set"

module BoardMove
  # Native topic tracking may be sparse: an explicit forum or all-board
  # mark often stands in for thousands of topic marks. RubyBoard represents
  # a contiguous prefix of the displayed post IDs. Timestamp-based boards
  # cannot always express that prefix exactly after a move.
  class NativeReadMarks
    PAGE = 250
    TOPIC_PAGE = 100
    MAX_MARK = 4_294_967_295
    CACHE_SIZE = 8
    Profile = Struct.new(:topics, :topic, :forum, :posts, :post, :stamp,
      :topic_marks, :forum_marks, :member, :marker, keyword_init: true)
    PHPBB = Profile.new(topics: "topics", topic: "topic_id", forum: "forum_id", posts: "posts", post: "post_id",
      stamp: "post_time", topic_marks: "topics_track", forum_marks: "forums_track", member: "user_id", marker: "mark_time").freeze
    SMF = Profile.new(topics: "topics", topic: "id_topic", forum: "id_board", posts: "messages", post: "id_msg",
      stamp: "id_msg", topic_marks: "log_topics", forum_marks: "log_mark_read", member: "id_member", marker: "id_msg").freeze
    MYBB = Profile.new(topics: "threads", topic: "tid", forum: "fid", posts: "posts", post: "pid",
      stamp: "dateline", topic_marks: "threadsread", forum_marks: "forumsread", member: "uid", marker: "dateline").freeze

    def initialize(db, engine, now: Time.now.to_i)
      raise Invalid, "Unsupported native read tracking profile" unless ENGINES.include?(engine)
      @db, @now = db, now
      @profile = engine.start_with?("phpbb") ? PHPBB : engine.start_with?("smf") ? SMF : MYBB
      @columns = {}
      @cache = {}
    end

    def export(package, members:, forums:, topics:, posts:)
      @package, @members, @posts = package, members, posts
      return if members.empty? || topics.empty? || posts.empty?
      unless structural_schema?
        return notice("source read tracking schema unavailable")
      end
      if !database_tracking?
        notice("browser read tracking is unavailable on an offline copy" + (phpbb? ? "; saved board-wide read marks retained" : ""))
        return unless phpbb?
      end
      @global = phpbb? ? global_marks : {}
      @age_floor = mybb? ? age_floor : 0
      # Source topic parents are checked against the exact included forums.
      # Accept forum zero only for an already-included phpBB global topic.
      parents = Hash.new { |hash, forum| hash[forum] = [] }
      topics.sort.each_slice(PAGE) do |page|
        @db.query("SELECT #{@profile.topic},#{@profile.forum} FROM {prefix}#{@profile.topics} WHERE #{@profile.topic} IN (#{id_list(page)})").rows.each do |topic, forum|
          parents[forum] << topic if forums.include?(forum) || (phpbb? && forum == 0)
        end
      end
      parents.sort.each do |forum, topic_ids|
        export_forum(forum, topic_ids.sort)
      end
    ensure
      @package = @members = @posts = @global = nil
    end

    def write(row, member:, topic:, post:, issues:, watches: nil)
      report = ->(reason) { issues << { "kind" => "read", "id" => row["topic"], "reason" => reason } }
      unless database_tracking? && structural_schema? && topic_marker_schema?
        return report.call("destination database topic tracking unavailable")
      end
      sequence, native_forum = write_topic(topic)
      unless sequence && (position = sequence.position(post))
        return report.call("destination read position unavailable")
      end
      mark, exact = sequence.timestamp_cutoff(position)
      unless mark
        return report.call("destination read position cannot be represented without hiding unread replies")
      end
      report.call("destination read marker can represent a shorter read prefix only") unless exact
      if mybb? && sequence.unread_min(position) && age_floor >= sequence.unread_min(position)
        report.call("destination MyBB age cutoff can mark older unread replies read")
      end
      fields = { @profile.member => member, @profile.topic => topic, @profile.marker => mark }
      if phpbb?
        return report.call("destination topic tracking forum column unavailable") unless columns(@profile.topic_marks).include?("forum_id")
        fields["forum_id"] = native_forum
      end
      unless @transactional
        @db.require_transactional!([@profile.topic_marks])
        @transactional = true
      end
      fields.merge!(watches.fields("log_topics", row)) if watches && @profile == SMF
      @db.insert(@profile.topic_marks, fields)
    end

    private

    # The cumulative maximum lets a native timestamp advance only over a
    # prefix whose every post was read. The suffix minimum detects later
    # backdated rows and supplies the earliest unread timestamp on return.
    class Sequence
      def initialize(rows)
        @ids, stamps = rows.transpose
        @ids ||= []
        stamps ||= []
        maximum = 0
        @prefix = stamps.map { |stamp| maximum = [maximum, stamp].max }
        minimum = nil
        @suffix = stamps.reverse.map { |stamp| minimum = minimum ? [minimum, stamp].min : stamp }.reverse
      end

      def min_stamp = @suffix.first
      def max_stamp = @prefix.last

      def read_prefix(mark)
        length = @prefix.bsearch_index { |stamp| stamp > mark } || @ids.size
        id = @ids[length - 1] if length.positive?
        [id, @suffix[length] && @suffix[length] <= mark]
      end

      def position(post)
        index = @ids.bsearch_index { |id| id >= post }
        index if index && @ids[index] == post
      end

      def unread_min(position) = @suffix[position + 1]

      def timestamp_cutoff(position)
        read_max = @prefix.fetch(position)
        unread = unread_min(position)
        mark = unread ? [read_max, unread - 1].min : read_max
        return unless mark.between?(0, MAX_MARK)
        [mark, mark == read_max]
      end
    end

    def phpbb? = @profile == PHPBB
    def mybb? = @profile == MYBB
    def valid_mark?(mark) = mark.is_a?(Integer) && mark.between?(0, MAX_MARK)
    def id_list(ids) = ids.map { |id| Integer(id) }.join(",")

    def next_cursor(row, previous)
      values = row.first(previous.length)
      unless values.all? { |value| value.is_a?(Integer) && value >= 0 } && (values <=> previous) == 1
        raise Invalid, "Invalid native read tracking cursor"
      end
      values
    end

    def columns(table)
      @columns[table] ||= @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE TABLE_SCHEMA=DATABASE() AND TABLE_NAME='{prefix}#{table}'").rows.flatten
    end

    def structural_schema?
      ([@profile.topic, @profile.forum] - columns(@profile.topics)).empty? &&
        ([@profile.topic, @profile.post, @profile.stamp] - columns(@profile.posts)).empty?
    end

    def topic_marker_schema?
      ([@profile.topic, @profile.member, @profile.marker] - columns(@profile.topic_marks)).empty?
    end

    def forum_marker_schema?
      ([@profile.forum, @profile.member, @profile.marker] - columns(@profile.forum_marks)).empty?
    end

    def setting(key)
      table, name, value = phpbb? ? %w[config config_name config_value] : %w[settings name value]
      return unless ([name, value] - columns(table)).empty?
      rows = @db.query("SELECT #{value} FROM {prefix}#{table} WHERE #{name}='#{key}' LIMIT 2").rows
      return if rows.empty?
      rows.size == 1 ? rows.first.first.to_s : "invalid"
    end

    def database_tracking?
      return @database_tracking if defined?(@database_tracking)
      @database_tracking = if phpbb?
        value = setting("load_db_lastread")
        value.nil? || value == "1"
      elsif mybb?
        days = tracking_days
        days.nil? || days.positive?
      else
        true
      end
    end

    def tracking_days
      return @tracking_days if defined?(@tracking_days)
      value = setting("threadreadcut")
      @tracking_days = if value.nil?
        nil
      elsif /\A\d{1,9}\z/.match?(value)
        value.to_i
      else
        0
      end
    end

    def age_floor
      days = tracking_days
      days&.positive? ? [@now - days * 86_400, 0].max : 0
    end

    def notice(reason, topic = 0)
      @package.add("issue", kind: "read", id: topic, reason: reason)
    end

    def global_marks
      return {} unless (%w[user_id user_lastmark] - columns("users")).empty?
      @members.sort.each_slice(PAGE).each_with_object({}) do |page, marks|
        @db.query(<<~SQL).rows.each do |member, mark, count|
          SELECT user_id,MIN(user_lastmark),COUNT(*) FROM {prefix}users
          WHERE user_id IN (#{id_list(page)}) GROUP BY user_id
        SQL
          if valid_mark?(mark) && count == 1
            marks[member] = mark if mark.positive?
          else
            notice("invalid or duplicate board-wide read marker ignored")
          end
        end
      end
    end

    def export_forum(forum, topic_ids)
      board = forum_markers(forum)
      # Explicit board marks override the global fallback on phpBB; a zero
      # row can intentionally prevent advancing from a wider read mark.
      fallback = if mybb?
        result = @age_floor.positive? ? @members.to_h { |member| [member, @age_floor] } : {}
        board.each { |member, stamp| result[member] = [result.fetch(member, 0), stamp].max }
        result
      else
        @global.merge(board)
      end
      ordered_fallback = fallback.select { |_, mark| mark.positive? }.sort_by { |member, mark| [mark, member] }
      topic_ids.each_slice(TOPIC_PAGE) do |batch|
        marks = grouped_topic_marks(batch).to_enum
        current = next_marker_group(marks)
        grouped_posts(batch, source: true) do |topic, sequence|
          while current && current.first < topic
            current = next_marker_group(marks)
          end
          explicit = current && current.first == topic ? current.last : {}
          first = ordered_fallback.bsearch_index { |_, mark| mark >= sequence.min_stamp } || ordered_fallback.length
          eligible = ordered_fallback.drop(first).to_h
          explicit.each do |member, mark|
            eligible[member] = effective_mark(mark, fallback.fetch(member, 0), sequence)
          end
          irregular = false
          eligible.each do |member, mark|
            next unless mark.positive?
            post, gap = sequence.read_prefix(mark)
            irregular ||= gap
            @package.add("preference", kind: "read", member: member, topic: topic, post: post) if post
          end
          notice("nonchronological read state retained as a shorter prefix", topic) if irregular
        end
      end
    end

    def next_marker_group(marks)
      marks.next
    rescue StopIteration
      nil
    end

    def effective_mark(explicit, fallback, sequence)
      return 0 if explicit.nil?
      return explicit unless mybb?
      # MyBB lists a topic using the greater forum and thread cutoff. Its
      # newpost action can use an older explicit thread cutoff if the thread
      # has replies beyond the forum cutoff. Use that earlier position so an
      # imported marker cannot skip a reply the stock jump would show.
      return fallback if explicit.zero? || sequence.max_stamp <= fallback
      [explicit, @age_floor].max
    end

    def forum_markers(forum)
      return {} unless database_tracking? && forum_marker_schema?
      inside = 0
      marks = {}
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT #{@profile.member},MIN(#{@profile.marker}),COUNT(*)
          FROM {prefix}#{@profile.forum_marks}
          WHERE #{@profile.forum}=#{Integer(forum)} AND #{@profile.member}>#{inside}
          GROUP BY #{@profile.member} ORDER BY #{@profile.member} LIMIT #{PAGE}
        SQL
        rows.each do |member, mark, count|
          next unless @members.include?(member)
          if valid_mark?(mark) && count == 1
            marks[member] = mark
          else
            marks[member] = 0
            notice("invalid or duplicate board read marker ignored")
          end
        end
        break if rows.size < PAGE
        inside = next_cursor(rows.last, [inside]).first
      end
      marks
    end

    def grouped_topic_marks(topic_ids)
      return enum_for(__method__, topic_ids) unless block_given?
      return unless database_tracking? && topic_marker_schema?
      last_topic = last_member = 0
      current = nil
      members = {}
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT #{@profile.topic},#{@profile.member},MIN(#{@profile.marker}),COUNT(*)
          FROM {prefix}#{@profile.topic_marks}
          WHERE #{@profile.topic} IN (#{id_list(topic_ids)}) AND (#{@profile.topic},#{@profile.member})>(#{last_topic},#{last_member})
          GROUP BY #{@profile.topic},#{@profile.member} ORDER BY #{@profile.topic},#{@profile.member} LIMIT #{PAGE}
        SQL
        rows.each do |topic, member, mark, count|
          if current && current != topic
            yield current, members unless members.empty?
            members = {}
          end
          current = topic
          next unless @members.include?(member)
          if valid_mark?(mark) && count == 1
            members[member] = mark
          else
            members[member] = nil
            notice("invalid or duplicate topic read marker ignored", topic)
          end
        end
        break if rows.size < PAGE
        last_topic, last_member = next_cursor(rows.last, [last_topic, last_member])
      end
      yield current, members if current && members.any?
    end

    def grouped_posts(topic_ids, source:)
      # SMF flags an edited message unread using its modification message
      # number, while jump URLs are still ordered by original message ID.
      # Preserve the shorter prefix when those two orders differ.
      stamp_column = if @profile == SMF && columns(@profile.posts).include?("id_msg_modified")
        "GREATEST(id_msg,COALESCE(id_msg_modified,id_msg))"
      else
        @profile.stamp
      end
      last_topic = last_post = 0
      topic = nil
      sequence = []
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT #{@profile.topic},#{@profile.post},#{stamp_column}
          FROM {prefix}#{@profile.posts}
          WHERE #{@profile.topic} IN (#{id_list(topic_ids)}) AND (#{@profile.topic},#{@profile.post})>(#{last_topic},#{last_post})
          ORDER BY #{@profile.topic},#{@profile.post} LIMIT #{PAGE}
        SQL
        rows.each do |tid, post, stamp|
          next if source && !@posts.include?(post)
          if topic && topic != tid
            yield topic, Sequence.new(sequence)
            sequence = []
          end
          topic = tid
          unless valid_mark?(stamp)
            notice("invalid source post read timestamp; position left unread", tid) if source
            stamp = MAX_MARK + 1
          end
          sequence << [post, stamp]
        end
        break if rows.size < PAGE
        last_topic, last_post = next_cursor(rows.last, [last_topic, last_post])
      end
      yield topic, Sequence.new(sequence) if topic && sequence.any?
    end

    def write_topic(topic)
      known = @cache.delete(topic)
      if known
        @cache[topic] = known
        return known
      end
      native_forum = @db.query("SELECT #{@profile.forum} FROM {prefix}#{@profile.topics} WHERE #{@profile.topic}=#{Integer(topic)}").rows.dig(0, 0)
      return unless native_forum.is_a?(Integer)
      sequence = nil
      grouped_posts([topic], source: false) { |_, item| sequence = item }
      return unless sequence
      @cache.shift if @cache.size >= CACHE_SIZE
      @cache[topic] = [sequence, native_forum]
    end
  end
end
