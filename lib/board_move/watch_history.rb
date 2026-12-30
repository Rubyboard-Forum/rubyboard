require "set"
require_relative "community_history"

module BoardMove
  # These details describe past subscriptions and read positions. They can
  # never be used to create a subscription or choose a delivery channel.
  class WatchHistory < CommunityHistory
    KIND = "watch_state"
    PHPBB = {
      "topics_watch" => record(KIND, %w[topic_id user_id], %w[notify_status], member: "user_id", topic: "topic_id"),
      "forums_watch" => record(KIND, %w[forum_id user_id], %w[notify_status], member: "user_id", forum: "forum_id")
    }.freeze
    MYBB = {
      "threadsubscriptions" => record(KIND, "sid", %w[uid tid dateline], time: "dateline", member: "uid", topic: "tid")
    }.freeze
    SMF = {
      "log_topics" => record(KIND, %w[id_topic id_member], %w[id_msg unwatched], member: "id_member", topic: "id_topic")
    }.freeze

    def self.definitions(engine)
      case engine
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33" then PHPBB
      when "mybb18" then MYBB
      when "smf20", "smf21" then SMF
      else {}
      end
    end

    def self.validate!(row)
      super
      fields = row.fetch("data")
      valid = case row["table"]
      when "threadsubscriptions" then HistoryRecord.timestamp?(fields["dateline"])
      when "log_topics" then HistoryRecord.timestamp?(fields["id_msg"]) && [0, 1].include?(fields["unwatched"])
      else [0, 1].include?(fields["notify_status"])
      end
      unless valid && row.fetch("original").size == 2 && fields.values.all?(Integer)
        raise Invalid, "Invalid native watch state"
      end
    end

    def export(package, links:)
      return unless BoardMove.preserve_watches?
      package.history_key
      origin = SecureRandom.hex(16)
      self.class.definitions(@engine).each do |table, definition|
        next unless @db.table_names.include?(table)
        available = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.map(&:first)
        # SMF 2.0 normally has no suppression flag. Do not invent one.
        next if table == "log_topics" && !available.include?("unwatched")
        if (definition.columns - available).any?
          package.add("issue", kind: KIND, id: 0, reason: "Watch state omitted for incomplete #{table} columns")
          next
        end
        omitted = index = 0
        each_row(table, definition) do |fields|
          refs = definition.references(fields)
          unless refs.size == 2 && refs.all? { |key, id| links.fetch(key).include?(id) }
            omitted += 1
            next
          end
          index += 1
          row = refs.merge("kind" => KIND, "table" => table, "id" => fields.fetch("sid", index),
            "data" => fields, "time" => definition.timestamp(fields))
          package.add_history(HistoryRecord.build(row, engine: @engine, origin: origin), preserved: true)
        end
        if omitted.positive?
          package.add("issue", kind: KIND, id: 0, reason: "#{omitted} #{table} entries omitted for unavailable members or targets")
        end
      end
    end

    # Validated history is already retained in full by NativeHistory. This
    # opt-in affects only inserts made by this move, never pre-existing rows.
    class Restore
      COLUMNS = { "forums_watch" => "notify_status", "topics_watch" => "notify_status",
        "log_topics" => "unwatched", "threadsubscriptions" => "dateline" }.freeze
      UNREAD_MUTE = :unread_mute

      attr_reader :counts

      def initialize(db, engine)
        @db, @engine = db, engine
        @enabled = BoardMove.restore_watches?
        @counts = { restored: 0, skipped: 0, conflicts: 0 } if @enabled
        @decisions = Digest::SHA256.new
        @pending, @compatible, @subscribed = {}, {}, Set.new
      end

      def observe(row)
        return unless @enabled
        if row["type"] == "follow" && row["kind"] == "subscription" && @engine.start_with?("smf")
          @subscribed << [row["member"], row["topic"]]
        end
        return unless row["type"] == "history"
        record = row.fetch("record")
        return unless record["kind"] == KIND
        table = record["table"]
        member, target = record.values_at("member", table == "forums_watch" ? "forum" : "topic")
        # phpBB 3.0 can deliver by email after activation. Its watches
        # stay protected even when the owner selects native restoration.
        unless @engine != "phpbb30" && WatchHistory.definitions(@engine).key?(table) && member && target
          @counts[:skipped] += 1
          return
        end
        key = [table, member, target]
        if @pending.key?(key)
          @counts[:conflicts] += @pending[key] ? 2 : 1
          @pending[key] = nil
        else
          # A large SMF board can have millions of marks. Retain only
          # the setting, never an entire history row per member and topic.
          data = record.fetch("data")
          @pending[key] = if table == "log_topics" && data["id_msg"].zero? && data["unwatched"] == 1
            UNREAD_MUTE
          else
            data.fetch(COLUMNS.fetch(table))
          end
        end
      end

      # Called only for a newly inserted follow or independently verified
      # read position. Never use an archived native user ID or post ID here.
      def fields(table, row)
        return {} unless @enabled
        member, target = row.values_at("member", table == "forums_watch" ? "forum" : "topic")
        key = [table, member, target]
        value = @pending.delete(key)
        return {} if value.nil?
        if (table == "log_topics" && @subscribed.include?([member, target])) || !compatible?(table)
          @counts[:skipped] += 1
          return {}
        end
        column = COLUMNS.fetch(table)
        value = 1 if value == UNREAD_MUTE
        @counts[:restored] += 1
        @decisions.update(JSON.generate([*key, value]))
        { column => value }
      end

      def finish(accounts:, topics:, issue:)
        return unless @enabled
        # Stock SMF creates a log_topics row on "ignore" before any post
        # has been read. Keep zero, never borrow a native read position.
        @pending.each do |(table, member, target), value|
          next unless value == UNREAD_MUTE
          next unless accounts.ids[member] && topics[target] && !accounts.guest?("author" => member)
          extra = fields(table, { "member" => member, "topic" => target })
          next if extra.empty?
          @db.insert(table, extra.merge(id_member: accounts.ids.fetch(member), id_topic: topics.fetch(target), id_msg: 0))
        end
        @counts[:skipped] += @pending.count { |_, value| !value.nil? }
        @pending.clear
        if @counts[:skipped].positive? || @counts[:conflicts].positive?
          issue.call(KIND, 0, "Ineligible or ambiguous watch settings kept only in protected history")
        end
      end

      def approval_input = [counts, @decisions.hexdigest]

      private

      def compatible?(table)
        return @compatible[table] if @compatible.key?(table)
        return @compatible[table] = false unless @db.table_names.include?(table)
        columns = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.to_h { |name, type, _, _, default, *| [name, [type, default]] }
        definition = WatchHistory.definitions(@engine).fetch(table)
        column = COLUMNS.fetch(table)
        type, default = columns.fetch(column, [])
        # Reject schemas where zero would loosen the destination default.
        storage = if column == "dateline"
          /\A(?:int|bigint)(?:\(\d+\))? unsigned\z/
        else
          /\Atinyint(?:\(\d+\))?(?: unsigned)?\z/
        end
        valid = (definition.columns - columns.keys).empty? && storage.match?(type.to_s) && default.to_s == "0"
        @db.require_transactional!([table]) if valid
        @compatible[table] = valid
      end
    end
  end
end
