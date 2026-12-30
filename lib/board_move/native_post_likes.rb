require "set"
require_relative "native_post_controls"

module BoardMove
  # The stock SMF 2.1 relationship is one member liking one published
  # message. The counter is a cache, not evidence of additional members.
  class NativePostLikes
    POST_LIMIT = 2**32 - 1
    MEMBER_LIMIT = 2**24 - 1
    TIME_LIMIT = 2**32 - 1
    PORTABLE_LIMIT = 2**63 - 1
    COUNT_LIMIT = 65_535
    POST_BATCH = 250
    LIKE_BATCH = 500
    INTEGER_BITS = { "tinyint" => 8, "smallint" => 16, "mediumint" => 24, "int" => 32, "bigint" => 64 }.freeze
    FIELDS = %w[member post time].freeze

    def initialize(db, engine, issue:)
      raise Invalid, "Unsupported native post-like profile" unless ENGINES.include?(engine)
      @db, @engine, @issue = db, engine, issue
      @types = {}
      @destination_posts = {}
      @post_sources = {}
      @member_sources = {}
      @source_posts = {}
      @source_members = {}
      @verified_members = {}
      @written = 0
      @cutoff = Time.now.to_i
    end

    def supported?
      return @supported if defined?(@supported)
      @supported = @engine == "smf21" &&
        %w[content_id id_member like_time].all? { |name| integer?("user_likes", name) } &&
        %w[char varchar].include?(types("user_likes").dig("content_type", 0)) &&
        types("user_likes").dig("content_type", 2).to_i >= 3 &&
        %w[id_msg id_member likes].all? { |name| integer?("messages", name) } &&
        integer?("members", "id_member")
    end

    # Read only requested published messages and mapped members, in bounded
    # batches. The aggregate query deliberately includes rows stock SMF
    # would count with its column collation. Only the exact literal msg
    # qualifies as portable message evidence.
    def read(posts:, members:)
      return enum_for(__method__, posts: posts, members: members) unless block_given?
      unless supported?
        review(0, "Stock SMF post-like schema unavailable; likes omitted") if @engine == "smf21"
        return
      end
      included = members.to_set
      posts.to_set.each_slice(POST_BATCH) do |page|
        unless page.all? { |id| post_id?(id) }
          raise Invalid, "Invalid native post-like selection"
        end
        published = publication.read(page.uniq)
        (page.uniq - published.keys).each { |id| review(id, "Post-like parent is not a verified published post") }
        next if published.empty?
        messages = message_rows(published.keys)
        (published.keys - messages.keys).each { |id| review(id, "Post-like parent metadata unavailable") }
        next if messages.empty?
        raw = raw_counts(messages.keys)
        retained = Hash.new(0)
        each_like_page(messages.keys) do |rows|
          candidates = rows.select { |post, member, multiplicity, stamp|
            messages.key?(post) && member_id?(member) && included.include?(member) &&
              messages.fetch(post).first != member && multiplicity == 1 && valid_time?(stamp)
          }
          actual_members = existing_members(candidates.map { |row| row.fetch(1) }.uniq)
          candidates.each do |post, member, _, stamp|
            next unless actual_members.include?(member)
            retained[post] += 1
            yield({ "post" => post, "member" => member, "time" => stamp })
          end
        end
        messages.each do |post, (_, cached)|
          counted = raw.fetch(post, 0)
          kept = retained[post]
          unless cached.is_a?(Integer) && cached.between?(0, COUNT_LIMIT) && cached == counted
            review(post, "Native post-like aggregate differs from its stored relationships")
          end
          if counted != kept
            review(post, "#{counted - kept} invalid, duplicate, excluded or future post-like relationships omitted")
          end
          review(post, "Retained post-like total exceeds native count capacity") if kept > COUNT_LIMIT
        end
      end
    end

    # The caller supplies the explicit maps it made for newly inserted posts
    # and accounts, in its existing write transaction. An already populated
    # target is never merged with earlier or unrelated reactions.
    def write(row, posts:, members:)
      unless valid_row?(row) && posts.is_a?(Hash) && members.is_a?(Hash)
        raise Invalid, "Invalid portable post-like record or mapping"
      end
      raise Invalid, "Native post-like write already finished" if @finished
      source = row.fetch("post")
      unless supported? && writable?
        return review(source, "Native post-like destination unavailable; relationship omitted")
      end
      unless valid_time?(row.fetch("time"))
        return review(source, "Future post-like timestamp omitted")
      end
      post = posts[source]
      member_source = row.fetch("member")
      member = members[member_source]
      unless post_id?(post) && member_id?(member)
        return review(source, "Post-like owner or post has no valid destination mapping")
      end
      unless post <= integer_capacity("user_likes", "content_id") && member <= integer_capacity("user_likes", "id_member") &&
          row.fetch("time") <= integer_capacity("user_likes", "like_time")
        return review(source, "Native post-like identifier or timestamp exceeds destination storage")
      end
      bind_mapping(@source_posts, @post_sources, source, post)
      bind_mapping(@source_members, @member_sources, member_source, member)
      @transactional ||= @db.require_transactional!(%w[user_likes messages members topics boards])
      target = @destination_posts.fetch(post) { @destination_posts[post] = prepare_destination(post, source) }
      return false unless target
      return review(source, "A member cannot like their own post") if target[:author] == member
      unless member_exists?(member)
        return review(source, "Post-like destination member unavailable")
      end
      if target[:count] >= count_capacity
        return review(source, "Native post-like count capacity reached; relationship omitted")
      end
      existing = @db.query(<<~SQL).rows
        SELECT id_member FROM {prefix}user_likes
        WHERE content_id=#{post} AND content_type='msg' AND id_member=#{member} FOR UPDATE
      SQL
      return review(source, "Duplicate mapped post-like relationship omitted") unless existing.empty?

      stamp = row.fetch("time")
      @db.insert("user_likes", content_id: post, content_type: "msg", id_member: member, like_time: stamp)
      inserted = @db.query(<<~SQL).rows
        SELECT content_type,id_member,like_time FROM {prefix}user_likes
        WHERE content_id=#{post} AND content_type='msg' AND id_member=#{member}
      SQL
      raise Invalid, "Native post-like insertion could not be verified" unless inserted == [["msg", member, stamp]]
      target[:count] += 1
      @written += 1
      true
    end

    # Count the actual database rows only for posts we populated. No alert,
    # member, preference, permission, or background task setting is changed.
    def finish
      return @written if @finished
      @destination_posts.each do |post, target|
        next unless target && target[:count].positive?
        rows = @db.query("SELECT id_member,likes FROM {prefix}messages WHERE id_msg=#{post} FOR UPDATE").rows
        unless rows == [[target[:author], 0]] && publication.read([post]).key?(post)
          raise Invalid, "Native post-like parent changed before count rebuild"
        end
        count, distinct, exact, owners = @db.query(<<~SQL).rows.first
          SELECT COUNT(*),COUNT(DISTINCT l.id_member),SUM(BINARY l.content_type='msg'),COUNT(m.id_member)
          FROM {prefix}user_likes l LEFT JOIN {prefix}members m ON m.id_member=l.id_member
          WHERE l.content_id=#{post} AND l.content_type='msg'
        SQL
        unless count == distinct && count == exact && count == owners && count == target[:count] && count.between?(1, count_capacity)
          raise Invalid, "Unexpected native post-like total before count rebuild"
        end
        @db.update("messages", "id_msg", post, likes: count)
        unless @db.query("SELECT likes FROM {prefix}messages WHERE id_msg=#{post}").rows == [[count]]
          raise Invalid, "Native post-like count rebuild could not be verified"
        end
      end
      @finished = true
      @written
    end

    private

    def post_id?(id) = id.is_a?(Integer) && id.between?(1, POST_LIMIT)
    def member_id?(id) = id.is_a?(Integer) && id.between?(1, MEMBER_LIMIT)
    def portable_id?(id) = id.is_a?(Integer) && id.between?(1, PORTABLE_LIMIT)
    def valid_time?(stamp) = stamp.is_a?(Integer) && stamp.between?(0, TIME_LIMIT) && stamp <= @cutoff

    def valid_row?(row)
      row.is_a?(Hash) && row.keys.all? { |key| key.is_a?(String) } &&
        (row.keys.sort == FIELDS || (row.keys.sort == FIELDS + ["type"] && row["type"] == "post_like")) &&
        portable_id?(row["post"]) && portable_id?(row["member"]) &&
        row["time"].is_a?(Integer) && row["time"].between?(0, TIME_LIMIT)
    end

    def review(id, reason)
      @issue.call("post_like", id, reason)
      false
    end

    def publication
      @publication ||= NativePostControls.new(@db, @engine, issue: ->(*) {})
    end

    def types(table)
      @types[table] ||= if @db.table_names.include?(table)
        @db.query(<<~SQL).rows.to_h { |name, type, specification, length| [name, [type, specification, length]] }
          SELECT column_name,data_type,column_type,character_maximum_length FROM information_schema.columns
          WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
        SQL
      else
        {}
      end
    end

    def integer?(table, name) = INTEGER_BITS.key?(types(table).dig(name, 0))

    def message_rows(ids)
      @db.query(<<~SQL).rows.group_by(&:first).filter_map do |id, records|
        SELECT id_msg,id_member,likes FROM {prefix}messages WHERE id_msg IN (#{ids.join(',')})
      SQL
        next unless records.one? && ids.include?(id)
        _, author, cached = records.first
        next unless author == 0 || member_id?(author)
        [id, [author, cached]]
      end.to_h
    end

    def raw_counts(ids)
      @db.query(<<~SQL).rows.to_h
        SELECT content_id,COUNT(*) FROM {prefix}user_likes
        WHERE content_id IN (#{ids.join(',')}) AND content_type='msg'
        GROUP BY content_id
      SQL
    end

    def each_like_page(ids)
      after = nil
      loop do
        cursor = after ? "AND (content_id,id_member)>(#{after.join(',')})" : ""
        rows = @db.query(<<~SQL).rows
          SELECT content_id,id_member,COUNT(*),MIN(like_time) FROM {prefix}user_likes
          WHERE content_id IN (#{ids.join(',')}) AND BINARY content_type='msg' AND id_member BETWEEN 1 AND #{MEMBER_LIMIT} #{cursor}
          GROUP BY content_id,id_member ORDER BY content_id,id_member LIMIT #{LIKE_BATCH}
        SQL
        break if rows.empty?
        yield rows
        break if rows.size < LIKE_BATCH
        after = rows.last.take(2)
      end
    end

    def existing_members(ids)
      return Set.new if ids.empty?
      @db.query(<<~SQL).rows.flatten.to_set
        SELECT id_member FROM {prefix}members WHERE id_member IN (#{ids.join(',')})
        GROUP BY id_member HAVING COUNT(*)=1
      SQL
    end

    def writable?
      return @writable if defined?(@writable)
      unique = @db.query(<<~SQL).rows.group_by(&:first)
        SELECT index_name,seq_in_index,column_name,sub_part FROM information_schema.statistics
        WHERE table_schema=DATABASE() AND table_name='{prefix}user_likes' AND non_unique=0
        ORDER BY index_name,seq_in_index
      SQL
      unique_key = unique.values.any? do |rows|
        rows.all? { |_, _, column, prefix| column.is_a?(String) && prefix.nil? } &&
          rows.map { |_, _, column, _| column }.sort == %w[content_id content_type id_member]
      end
      no_triggers = @db.query(<<~SQL).rows.empty?
        SELECT 1 FROM information_schema.triggers WHERE trigger_schema=DATABASE()
        AND event_object_table IN ('{prefix}messages','{prefix}user_likes') LIMIT 1
      SQL
      @writable = unique_key && no_triggers
    end

    def integer_capacity(table, column)
      type, specification = types(table).fetch(column)
      bits = INTEGER_BITS.fetch(type) - (specification.include?("unsigned") ? 0 : 1)
      2**bits - 1
    end

    def count_capacity
      [COUNT_LIMIT, integer_capacity("messages", "likes")].min
    end

    def bind_mapping(sources, targets, source, target)
      unless (!sources.key?(source) || sources[source] == target) && (!targets.key?(target) || targets[target] == source)
        raise Invalid, "Ambiguous mapped post-like identity"
      end
      sources[source], targets[target] = target, source
    end

    def prepare_destination(post, source)
      rows = @db.query("SELECT id_member,likes FROM {prefix}messages WHERE id_msg=#{post} FOR UPDATE").rows
      return review(source, "Post-like destination is not a verified published post") unless rows.one? && publication.read([post]).key?(post)
      author, cached = rows.first
      return review(source, "Post-like destination author unavailable") unless author == 0 || member_id?(author)
      old = @db.query("SELECT id_member FROM {prefix}user_likes WHERE content_id=#{post} AND content_type='msg' LIMIT 1 FOR UPDATE").rows
      return review(source, "Post-like destination is not a new empty reaction set") unless cached == 0 && old.empty?
      { author: author, count: 0 }
    end

    def member_exists?(member)
      @verified_members.fetch(member) do
        @verified_members[member] = @db.query("SELECT id_member FROM {prefix}members WHERE id_member=#{member} FOR UPDATE").rows == [[member]]
      end
    end
  end
end
