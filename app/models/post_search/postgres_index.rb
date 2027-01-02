class PostSearch
  module PostgresIndex
    POST_TRIGGER = <<~SQL
      CREATE OR REPLACE FUNCTION rubyboard_index_post() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'DELETE' THEN
          DELETE FROM post_search_index WHERE post_id = OLD.id;
          RETURN OLD;
        END IF;

        IF NEW.removed_at IS NOT NULL THEN
          DELETE FROM post_search_index WHERE post_id = NEW.id;
        ELSE
          INSERT INTO post_search_index(post_id, title, body)
          SELECT NEW.id, title, COALESCE(NEW.subject || ' ', '') || NEW.body
          FROM topics WHERE id = NEW.topic_id FOR NO KEY UPDATE
          ON CONFLICT (post_id) DO UPDATE SET title = EXCLUDED.title, body = EXCLUDED.body;
        END IF;
        RETURN NEW;
      END;
      $$
    SQL
    TITLE_TRIGGER = <<~SQL
      CREATE OR REPLACE FUNCTION rubyboard_index_topic_title() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        UPDATE post_search_index SET title = NEW.title
        WHERE post_id IN (SELECT id FROM posts WHERE topic_id = NEW.id AND removed_at IS NULL);
        RETURN NEW;
      END;
      $$
    SQL

    def self.filter(scope, words, body: nil)
      expression = words.map { |word| "'#{word}':*" }.join(body == :any ? " | " : " & ")
      unless body
        return scope.where(<<~SQL.squish, expression)
          posts.id IN (SELECT post_id FROM post_search_index
            WHERE document @@ to_tsquery('simple'::regconfig, ?))
        SQL
      end

      # Keep the expression identical to index_post_search_text. Unwrap
      # punctuation so a literal <edition> in a subject remains searchable.
      scope.where(<<~'SQL'.squish, expression)
        posts.id IN (SELECT post_id FROM post_search_index
          WHERE to_tsvector('simple'::regconfig, regexp_replace(body, '[[:space:][:punct:]\u2000-\u206f]+', ' ', 'g'))
            @@ to_tsquery('simple'::regconfig, ?))
      SQL
    end

    def self.ensure_ready!(db)
      rebuild!(db, if_needed: true) unless ready?(db)
    end

    def self.rebuild!(db, if_needed: false)
      db.transaction do
        db.execute("LOCK TABLE posts, topics IN SHARE ROW EXCLUSIVE MODE")
        next if if_needed && ready?(db)

        # Serialize reading a topic title with renames, including concurrent replies.
        db.execute(POST_TRIGGER)
        db.execute(TITLE_TRIGGER)
        db.execute(<<~SQL)
          CREATE OR REPLACE TRIGGER index_changed_post
          AFTER INSERT OR UPDATE OF body, subject, topic_id, removed_at OR DELETE ON posts
          FOR EACH ROW EXECUTE FUNCTION rubyboard_index_post()
        SQL
        db.execute(<<~SQL)
          CREATE OR REPLACE TRIGGER index_changed_topic_title
          AFTER UPDATE OF title ON topics
          FOR EACH ROW WHEN (OLD.title IS DISTINCT FROM NEW.title)
          EXECUTE FUNCTION rubyboard_index_topic_title()
        SQL
        db.execute("DELETE FROM post_search_index")
        db.execute(<<~SQL)
          INSERT INTO post_search_index(post_id, title, body)
          SELECT posts.id, topics.title, COALESCE(posts.subject || ' ', '') || posts.body
          FROM posts JOIN topics ON topics.id = posts.topic_id
          WHERE posts.removed_at IS NULL
        SQL
      end
    end

    def self.ready?(db)
      db.select_value(<<~SQL) == 2
        SELECT COUNT(*) FROM pg_trigger
        WHERE NOT tgisinternal AND tgenabled IN ('O', 'A')
        AND ((tgrelid = 'posts'::regclass AND tgname = 'index_changed_post')
          OR (tgrelid = 'topics'::regclass AND tgname = 'index_changed_topic_title'))
      SQL
    end
    private_class_method :ready?
  end
end
