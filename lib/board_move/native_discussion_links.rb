require_relative "discussion_link"

module BoardMove
  # The destination owns its URL space. Never insert a fake post or
  # publish a global sticky to imitate an address on another installation.
  class NativeDiscussionLinks
    def initialize(db, engine, issue:)
      @db, @engine, @issue = db, engine, issue
      @links = []
    end

    def add(row)
      kind = DiscussionLink.validate!(row)
      raise Invalid, "An old link must include its source" unless row["type"] == "board_pin" || row["source"]
      @links << [kind, row]
    end

    def any? = @links.any?

    def apply(history, forums:, topics:, posts:)
      mappings = { "forum" => forums, "topic" => topics, "post" => posts }
      unless history.prepared?
        @links.group_by { |_, row| row["type"] }.each do |type, omitted|
          @issue.call(type, 0, "Prepare protected history to retain #{omitted.size} earlier links or board-wide pins")
        end
        return
      end
      @links.each_slice(500) do |batch|
        batch.group_by(&:first).each do |kind, rows|
          targets = mappings.fetch(kind)
          ids = rows.map { |_, row| targets.fetch(row.fetch(kind)) }
          state = identities(kind, ids)
          rows.zip(ids).each do |(_, row), id|
            signature, pin = state.fetch(id)
            if row["type"] == "board_pin"
              raise Invalid, "Missing local sticky for board announcement" unless pin == 1
              @issue.call("board_pin", row["topic"], "Board announcement kept as a forum sticky pending audience review")
            end
            history.save_discussion_link(kind, id, row.except(kind).merge("signature" => signature))
          end
        end
      end
    end

    def export(package, saved:, forums:, topics:, posts:, native_pins:)
      included = { "forum" => forums, "topic" => topics, "post" => posts }
      saved.each_slice(500) do |batch|
        batch.group_by { |entry| DiscussionLink::TARGETS.fetch(entry.dig("data", "type")) }.each do |kind, rows|
          state = identities(kind, rows.map { |entry| entry.fetch(kind) })
          rows.each do |entry|
            id = entry.fetch(kind)
            data = entry.fetch("data")
            type = data.fetch("type")
            signature, pin = state[id]
            next if type == "board_pin" && native_pins.include?(id)
            unless included.fetch(kind).include?(id) && signature == data.fetch("signature") &&
                (type != "board_pin" || pin == 1)
              @issue.call(type, id, "Original target changed, disappeared or was unpinned. Check the old link")
              next
            end
            package.add(type, **data.except("type", "signature").merge(kind => id))
          end
        end
      end
    end

    # Compare stable native properties, excluding counters and reply dates.
    # An edited title should never invalidate an otherwise live topic URL.
    def identities(kind, ids)
      table, key, fields, pin = columns(kind)
      @db.query(<<~SQL).rows.to_h do |id, sticky, *values|
        SELECT #{key},#{pin || 0},#{fields} FROM {prefix}#{table}
        WHERE #{key} IN (#{ids.uniq.map { |id| Integer(id) }.join(",")})
      SQL
        [id, [Digest::SHA256.hexdigest([@engine, kind, id, *values].to_json), sticky]]
      end
    end

    private

    def columns(kind)
      case @engine
      when "mybb18"
        case kind
        when "forum" then ["forums", "fid", "name,type"]
        when "topic" then ["threads", "tid", "firstpost,dateline,uid", "sticky"]
        when "post" then ["posts", "pid", "uid,dateline"]
        end
      when "smf20", "smf21"
        case kind
        when "forum" then ["boards", "id_board", "name"]
        when "topic" then ["topics", "id_topic", "id_first_msg,id_member_started", "is_sticky"]
        when "post" then ["messages", "id_msg", "id_member,poster_time"]
        end
      else
        case kind
        when "forum" then ["forums", "forum_id", "forum_name,forum_type"]
        when "topic" then ["topics", "topic_id", "topic_first_post_id,topic_time,topic_poster", "topic_type"]
        when "post" then ["posts", "post_id", "poster_id,post_time"]
        end
      end
    end
  end
end
