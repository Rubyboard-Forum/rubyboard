require_relative "native_read_marks"

module BoardMove
  class NativePreferences
    def initialize(db, engine, watches: nil)
      @watches = watches
      @db, @engine = db, engine
      @tables = db.table_names
      @checked = {}
      @blocked = Set.new
      @lists = Hash.new { |hash, key| hash[key] = [] }
      @read_marks = NativeReadMarks.new(db, engine)
    end

    def export(package, members:, forums:, topics:, posts:)
      @package, @members, @forums = package, members, forums
      @read_marks.export(package, members: members, forums: forums, topics: topics, posts: posts)
      if phpbb?
        watches("forums_watch", "user_id", "forum_id")
        rows("zebra", "user_id,zebra_id", "foe=1") { |id, peer| pair("ignore", id, peer) }
      elsif smf?
        watches("log_notify", "id_member", "id_board", "id_board>0 AND id_topic=0")
        hide_posts = smf_hides_ignored_posts?
        rows("members", "id_member,pm_ignore_list,ignore_boards") do |id, blocked, muted|
          numbers(blocked).each do |peer|
            pair("block", id, peer)
            pair("ignore", id, peer) if hide_posts
          end
          numbers(muted).each { |forum| forum_setting("mute", id, forum) }
        end
      else
        watches("forumsubscriptions", "uid", "fid")
        rows("users", "uid,ignorelist") do |id, list|
          numbers(list).each do |peer|
            pair("ignore", id, peer)
            pair("block", id, peer)
          end
        end
      end
    end

    def apply(row, members:, forums:, topics:, posts:, issues:)
      id = members.fetch(row.fetch("member"))
      forum = forums.fetch(row["forum"]) if row["forum"]
      topic = topics.fetch(row["topic"]) if row["topic"] && !row["topic"].zero?
      kind = row.fetch("kind")
      case kind
      when "watch"
        if phpbb?
          extra = @watches ? @watches.fields("forums_watch", row) : {}
          insert("forums_watch", user_id: id, forum_id: forum, **extra)
        elsif smf?
          insert("log_notify", id_member: id, id_topic: 0, id_board: forum)
        else
          insert("forumsubscriptions", uid: id, fid: forum)
        end
      when "read"
        @read_marks.write(row, member: id, topic: topic, post: posts.fetch(row["post"]), issues: issues, watches: @watches)
      when "ignore"
        peer = members.fetch(row["peer"])
        return insert("zebra", user_id: id, zebra_id: peer, foe: 1) if phpbb?
        return @lists[[id, :ignorelist]] << peer unless smf?
        unsupported(issues, kind, row)
      when "block"
        @blocked << row.fetch("member")
        unless phpbb?
          field = smf? ? :pm_ignore_list : :ignorelist
          return @lists[[id, field]] << members.fetch(row.fetch("peer"))
        end
        unsupported(issues, kind, row)
      when "mute"
        return @lists[[id, :ignore_boards]] << forum if smf?
        unsupported(issues, kind, row)
      else
        unsupported(issues, kind, row)
      end
    end

    def blocked_senders?(member) = @blocked.include?(member)

    def finish
      @lists.each do |(id, field), values|
        table, key = smf? ? %w[members id_member] : %w[users uid]
        @db.update(table, key, id, field => values.uniq.join(","))
      end
    end

    private

    def phpbb? = @engine.start_with?("phpbb")
    def smf? = @engine.start_with?("smf")
    def numbers(list)
      list.to_s.split(",").filter_map do |token|
        digits = token.strip
        digits.to_i if /\A[1-9][0-9]{0,18}\z/.match?(digits)
      end.uniq
    end

    def smf_hides_ignored_posts?
      return false unless @tables.include?("settings")
      rows = @db.query(<<~SQL).rows
        SELECT variable,value FROM {prefix}settings
        WHERE variable IN ('enable_buddylist','posts_apply_ignore_list')
      SQL
      rows.size == 2 && rows.to_h.values_at("enable_buddylist", "posts_apply_ignore_list") == %w[1 1]
    end

    def insert(table, fields)
      @checked[table] ||= @db.require_transactional!([table])
      @db.insert(table, fields)
    end

    def unsupported(issues, kind, row)
      issues << { "kind" => kind, "id" => row["id"] || row["member"], "reason" => "no equivalent, left private" }
    end

    def rows(table, columns, where = "1=1")
      return unless @tables.include?(table)
      offset = 0
      loop do
        result = @db.query("SELECT #{columns} FROM {prefix}#{table} m WHERE #{where} ORDER BY 1,2 LIMIT 250 OFFSET #{offset}").rows
        result.each { |row| yield(*row) }
        break if result.size < 250
        offset += result.size
      end
    end

    def watches(table, member, forum, condition = "1=1")
      rows(table, "DISTINCT #{member},#{forum}", condition) { |id, fid| forum_setting("watch", id, fid) }
    end

    def forum_setting(kind, id, forum)
      return unless @members.include?(id) && @forums.include?(forum)
      @package.add("preference", kind: kind, member: id, forum: forum)
    end

    def pair(kind, id, peer)
      return unless @members.include?(id) && @members.include?(peer) && id != peer
      @package.add("preference", kind: kind, member: id, peer: peer)
    end
  end
end
