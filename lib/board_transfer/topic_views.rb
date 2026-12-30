require_relative "counter"

module BoardTransfer
  # Read only the counters of discussions already selected for transfer.
  # A page may end halfway through a topic. Look up each topic just once.
  class TopicViews
    def initialize(db, engine)
      @db = db
      @table, @key, @field = case engine
      when "mybb18" then %w[threads tid views]
      when "smf11" then %w[topics ID_TOPIC numViews]
      when "smf20", "smf21" then %w[topics id_topic num_views]
      else %w[topics topic_id topic_views]
      end
      column = columns(@table).find { |name, _| name.casecmp?(@field) }
      @limit = Counter.limit(column[1]) if column
      @queue = engine == "mybb18" && db.table_names.include?("threadviews")
      if @queue
        field = columns("threadviews").find { |name, _| name == "tid" }
        raise Invalid, "Review the MyBB delayed view table before moving discussions" unless field
        Counter.limit(field[1])
      end
    end

    def read(ids)
      return {} if ids.empty?
      selection = ids.map { |id| Integer(id) }.join(",")
      result = ids.to_h { |id| [id, 0] }
      if @limit
        rows = @db.query("SELECT #{@key}, #{@field} FROM {prefix}#{@table} WHERE #{@key} IN (#{selection})").rows
        unless rows.map(&:first).sort == ids.sort && ids.uniq.size == ids.size
          raise Invalid, "Incomplete or repeated topic view counts"
        end
        rows.each do |id, total|
          check!(total)
          result[id] = total
        end
      end
      if @queue
        # The MyBB task adds one view for each pending row and then clears
        # the queue. Never run it, or copy its rows to the new database.
        pending = @db.query("SELECT tid, COUNT(*) FROM {prefix}threadviews WHERE tid IN (#{selection}) GROUP BY tid").rows
        if pending.any? && delayed?
          pending.each do |id, count|
            unless result.key?(id) && count.is_a?(Integer) && count.positive?
              raise Invalid, "Unknown topic on the MyBB delayed view queue"
            end
            result[id] += count
            check!(result.fetch(id))
          end
        end
      end
      result
    end

    def fields(total)
      check!(total)
      if total > (@limit || 0)
        raise Invalid, "Topic views do not fit #{@table}.#{@field}. Review the destination before retrying"
      end
      @limit ? { @field => total } : {}
    end

    def check_destination!(topic)
      return unless @queue
      pending = @db.query("SELECT 1 FROM {prefix}threadviews WHERE tid=#{Integer(topic)} LIMIT 1 FOR UPDATE")
      raise Invalid, "A new topic ID has existing delayed views. Check the stopped MyBB copy" if pending.rows.any?
    end

    private

    def columns(table)
      @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows
    end

    def check!(total)
      raise Invalid, "Invalid topic view count" unless BoardTransfer.valid_views?(total)
    end

    def delayed?
      return @delayed if defined?(@delayed)
      if @db.table_names.include?("settings") && (%w[name value] - columns("settings").map(&:first)).empty?
        rows = @db.query("SELECT value FROM {prefix}settings WHERE name='delayedthreadviews'").rows
        return @delayed = rows.first.first.to_s == "1" if rows.one? && %w[0 1].include?(rows.first.first.to_s)
      end
      raise Invalid, "MyBB has queued views but no clear delayedthreadviews setting. Reconcile the queue first"
    end
  end
end
