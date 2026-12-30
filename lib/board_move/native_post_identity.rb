require "digest"
require "json"

module BoardMove
  # Original held files can return only to the same retained post. A post
  # move or edit does not create a new post identity; a reused ID or changed
  # author does. The caller separately controls which posts it exports.
  class NativePostIdentity
    BATCH = 250

    def initialize(db, engine)
      raise Invalid, "Unknown native post profile" unless ENGINES.include?(engine)
      @db, @engine = db, engine
      @columns = {}
      @primed = {}
    end

    # Optional bounded prefetch for an authenticated, immutable snapshot.
    # Calling prime again refreshes those IDs. Discard the instance after
    # the snapshot; unprimed captures always read current native rows.
    def prime(post_ids)
      ids = post_ids.select { |id| valid_id?(id) }.uniq
      ids.each_slice(BATCH) do |page|
        @primed.merge!(fetch(page))
      end
      self
    end

    # Bounded callers can read a fresh page without retaining all preceding
    # post fingerprints. Schema observations are still reused.
    def capture_many(post_ids)
      ids = post_ids.select { |id| valid_id?(id) }.uniq
      ids.each_slice(BATCH).each_with_object({}) { |page, result| result.merge!(fetch(page)) }
    end

    def capture(post_id)
      return unless valid_id?(post_id)
      @primed.fetch(post_id) { fetch([post_id])[post_id] }
    end

    def matches?(post_id, digest)
      digest.is_a?(String) && digest.valid_encoding? && /\A[0-9a-f]{64}\z/.match?(digest) && capture(post_id) == digest
    end

    private

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")
    def guest = phpbb? ? 1 : 0
    def valid_id?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    def time?(stamp) = stamp.is_a?(Integer) && stamp.between?(0, 4_294_967_295)
    def text?(value) = value.is_a?(String) && value.valid_encoding? && !value.include?("\0")

    def fetch(ids)
      rows = if phpbb?
        phpbb_rows(ids)
      elsif smf?
        smf_rows(ids)
      else
        mybb_rows(ids)
      end
      grouped = rows.group_by(&:first)
      ids.to_h do |id|
        matches = grouped[id]
        [id, (fingerprint(matches.first) if matches&.one?)]
      end
    end

    def fingerprint(row)
      post, author, created, guest_name, account, registered, login = row
      return unless valid_id?(post) && time?(created) && author.is_a?(Integer)
      if author == guest
        return unless text?(guest_name)
        attribution = ["guest", guest_name]
      else
        return unless valid_id?(author) && author == account && time?(registered) && text?(login) && !login.empty?
        attribution = ["member", registered, login]
      end
      Digest::SHA256.hexdigest(JSON.generate([@engine, "post", post, author, created, attribution]))
    rescue JSON::GeneratorError
      nil
    end

    def phpbb_rows(ids)
      state = @engine == "phpbb30" ? "approved" : "visibility"
      return [] unless has_columns?("posts", %W[post_id poster_id post_time post_username topic_id forum_id post_#{state}]) &&
        has_columns?("topics", %W[topic_id forum_id topic_moved_id topic_type topic_#{state}]) &&
        has_columns?("forums", %w[forum_id forum_type]) && has_columns?("users", %w[user_id user_regdate username user_type])
      global = @engine == "phpbb30" ? "OR (p.forum_id=0 AND t.topic_type=3)" : ""
      @db.query(<<~SQL).rows
        SELECT p.post_id,p.poster_id,p.post_time,p.post_username,u.user_id,u.user_regdate,u.username
        FROM {prefix}posts p
        JOIN {prefix}topics t ON t.topic_id=p.topic_id AND t.forum_id=p.forum_id
        LEFT JOIN {prefix}forums f ON f.forum_id=p.forum_id
        LEFT JOIN {prefix}users u ON u.user_id=p.poster_id AND u.user_type<>2
        WHERE p.post_id IN (#{ids.join(',')}) AND p.post_#{state}=1 AND t.topic_#{state}=1 AND t.topic_moved_id=0
          AND (f.forum_type=1 #{global})
      SQL
    end

    def smf_rows(ids)
      return [] unless has_columns?("messages", %w[id_msg id_topic id_board id_member poster_time poster_name approved icon]) &&
        has_columns?("topics", %w[id_topic id_board id_first_msg approved] + (@engine == "smf21" ? ["id_redirect_topic"] : [])) &&
        has_columns?("boards", %w[id_board redirect]) && has_columns?("members", %w[id_member date_registered member_name])
      recycle = recycle_board
      return [] if recycle.nil?
      redirect = @engine == "smf20" ? "first.icon<>'moved'" : "t.id_redirect_topic=0"
      @db.query(<<~SQL).rows
        SELECT p.id_msg,p.id_member,p.poster_time,p.poster_name,u.id_member,u.date_registered,u.member_name
        FROM {prefix}messages p
        JOIN {prefix}topics t ON t.id_topic=p.id_topic AND t.id_board=p.id_board
        JOIN {prefix}messages first ON first.id_msg=t.id_first_msg AND first.id_topic=t.id_topic AND first.id_board=t.id_board
        JOIN {prefix}boards b ON b.id_board=p.id_board
        LEFT JOIN {prefix}members u ON u.id_member=p.id_member
        WHERE p.id_msg IN (#{ids.join(',')}) AND p.approved=1 AND t.approved=1 AND first.approved=1
          AND b.redirect='' AND b.id_board<>#{recycle} AND #{redirect}
      SQL
    end

    def mybb_rows(ids)
      return [] unless has_columns?("posts", %w[pid tid fid uid dateline username visible]) &&
        has_columns?("threads", %w[tid fid visible closed]) && has_columns?("forums", %w[fid type linkto]) &&
        has_columns?("users", %w[uid regdate username])
      @db.query(<<~SQL).rows
        SELECT p.pid,p.uid,p.dateline,p.username,u.uid,u.regdate,u.username
        FROM {prefix}posts p
        JOIN {prefix}threads t ON t.tid=p.tid AND t.fid=p.fid
        JOIN {prefix}forums f ON f.fid=p.fid
        LEFT JOIN {prefix}users u ON u.uid=p.uid
        WHERE p.pid IN (#{ids.join(',')}) AND p.visible=1 AND t.visible=1 AND t.closed NOT LIKE 'moved|%'
          AND f.type='f' AND f.linkto=''
      SQL
    end

    def recycle_board
      return 0 unless @db.table_names.include?("settings")
      return unless has_columns?("settings", %w[variable value])
      rows = @db.query("SELECT variable,value FROM {prefix}settings WHERE variable IN ('recycle_board','recycle_enable') LIMIT 3").rows
      settings = rows.to_h
      return unless settings.size == rows.size
      board = settings["recycle_board"].to_s
      return 0 if ["", "0"].include?(board) && ["", "0"].include?(settings["recycle_enable"].to_s)
      board.to_i if /\A[1-9]\d{0,9}\z/.match?(board)
    end

    def has_columns?(table, expected)
      @columns[table] ||= @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
      (expected - @columns[table]).empty?
    end
  end
end
