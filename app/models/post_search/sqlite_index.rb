class PostSearch
  module SqliteIndex
    # Keep the topic title separate so renaming it leaves reply subjects intact.
    POST_TEXT = "COALESCE(NEW.subject || ' ', '') || NEW.body"
    TRIGGERS = {
      index_new_post: <<~SQL,
        AFTER INSERT ON posts BEGIN
          INSERT INTO post_search_index(rowid, title, body)
          SELECT NEW.id, title, #{POST_TEXT} FROM topics WHERE id = NEW.topic_id AND NEW.removed_at IS NULL;
        END
      SQL
      index_changed_post: <<~SQL,
        AFTER UPDATE OF body, subject, topic_id, removed_at ON posts BEGIN
          DELETE FROM post_search_index WHERE rowid = NEW.id;
          INSERT INTO post_search_index(rowid, title, body)
          SELECT NEW.id, title, #{POST_TEXT} FROM topics WHERE id = NEW.topic_id AND NEW.removed_at IS NULL;
        END
      SQL
      unindex_deleted_post: <<~SQL,
        AFTER DELETE ON posts BEGIN
          DELETE FROM post_search_index WHERE rowid = OLD.id;
        END
      SQL
      index_changed_topic_title: <<~SQL
        AFTER UPDATE OF title ON topics BEGIN
          UPDATE post_search_index SET title = NEW.title
          WHERE rowid IN (SELECT id FROM posts WHERE topic_id = NEW.id AND removed_at IS NULL);
        END
      SQL
    }.freeze

    def self.filter(scope, words, body: nil)
      expression = words.map { |word| %Q{"#{word}"*} }.join(body == :any ? " OR " : " AND ")
      expression = "body : (#{expression})" if body
      scope.where("posts.id IN (SELECT rowid FROM post_search_index WHERE post_search_index MATCH ?)", expression)
    end

    def self.ensure_ready!(db)
      names = TRIGGERS.keys.map { |name| db.quote(name.to_s) }.join(", ")
      present = db.select_value("SELECT COUNT(*) FROM sqlite_schema WHERE type = 'trigger' AND name IN (#{names})")
      rebuild!(db) unless present == TRIGGERS.size
    end

    def self.rebuild!(db)
      db.transaction do
        TRIGGERS.each do |name, sql|
          db.execute("CREATE TRIGGER IF NOT EXISTS #{name} #{sql}")
        end
        db.execute("DELETE FROM post_search_index")
        db.execute(<<~SQL)
          INSERT INTO post_search_index(rowid, title, body)
          SELECT posts.id, topics.title, COALESCE(posts.subject || ' ', '') || posts.body
          FROM posts JOIN topics ON topics.id = posts.topic_id
          WHERE posts.removed_at IS NULL
        SQL
      end
    end
  end
end
