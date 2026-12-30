module BoardMove
  # phpBB's "you posted here" marker is a cache of registered authorship,
  # independent of subscriptions and last-read times. Derive it from the
  # posts just imported into a stopped board, using destination IDs.
  class PhpbbParticipation
    def initialize(db)
      @db = db
    end

    def rebuild(topic_ids:, user_ids:, post_count:)
      tracking = setting
      present = @db.table_names.include?("topics_posted")
      if !present && tracking == "1"
        raise Invalid, "phpBB participation tracking is enabled but topics_posted is missing"
      end
      return { state: "unavailable", pairs: 0 } unless present

      @db.require_transactional!(%w[topics_posted])
      # New native IDs are allocated above the existing sequence. Gaps can
      # arise on rollback. Refuse orphaned markers instead of deleting them.
      unused!("user_id", user_ids)
      topics = unused!("topic_id", topic_ids)
      return { state: tracking == "0" ? "disabled" : "unconfigured", pairs: 0 } unless tracking == "1"
      return { state: "enabled", pairs: 0 } if topic_ids.empty?

      total, expected = @db.query(<<~SQL).rows.fetch(0)
        SELECT COUNT(*), COUNT(DISTINCT IF(poster_id > 1, poster_id, NULL), topic_id)
        FROM {prefix}posts WHERE #{topics}
      SQL
      raise Invalid, "Unexpected posts in the imported phpBB topics" unless total == post_count

      @db.query(<<~SQL)
        INSERT INTO {prefix}topics_posted (user_id, topic_id, topic_posted)
        SELECT DISTINCT poster_id, topic_id, 1 FROM {prefix}posts
        WHERE #{topics} AND poster_id > 1
      SQL
      rows = @db.query(<<~SQL).rows
        SELECT COUNT(*), COUNT(DISTINCT m.user_id, m.topic_id),
               COUNT(IF(m.topic_posted = 1 AND m.user_id > 1 AND EXISTS (
                 SELECT 1 FROM {prefix}posts p WHERE p.topic_id = m.topic_id AND p.poster_id = m.user_id
               ), 1, NULL))
        FROM {prefix}topics_posted m WHERE m.#{topics}
      SQL
      unless rows == [[expected, expected, expected]]
        raise Invalid, "phpBB participation markers do not match imported authorship"
      end
      { state: "enabled", pairs: expected }
    end

    private

    def setting
      return unless @db.table_names.include?("config")
      rows = @db.query("SELECT config_value FROM {prefix}config WHERE config_name='load_db_track' FOR UPDATE").rows
      return if rows.empty?
      unless rows.size == 1 && %w[0 1].include?(rows.first.first)
        raise Invalid, "Review the phpBB load_db_track setting"
      end
      rows.first.first
    end

    def unused!(column, ids)
      return if ids.empty?
      unless ids.all? { |id| id.is_a?(Integer) && id.positive? }
        raise Invalid, "Invalid destination ID for phpBB participation"
      end
      first, last = ids.minmax
      condition = "#{column} BETWEEN #{first} AND #{last}"
      if @db.query("SELECT 1 FROM {prefix}topics_posted WHERE #{condition} LIMIT 1 FOR UPDATE").rows.any?
        raise Invalid, "Stale phpBB participation markers overlap new #{column} values"
      end
      condition
    end
  end
end
