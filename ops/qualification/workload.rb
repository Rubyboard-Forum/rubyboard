require "rack/mock"

module Qualification
  class Workload
    def run
      prepare
      database = postgres? ? "PostgreSQL #{db.select_value('SHOW server_version')}" : "SQLite #{SQLite3::SQLITE_VERSION}, #{db.select_value('PRAGMA journal_mode')}"
      puts "Ruby #{RUBY_VERSION}, Rails #{Rails.version}, #{database}"
      puts "Before: #{Member.count} members, #{Topic.count} topics, #{Post.count} posts"
      start = now
      gate = Queue.new
      threads = (0..2).map do |index|
        Thread.new do
          gate.pop
          index.zero? ? read : write(index)
        end
      end
      3.times { gate << true }
      samples = threads.map(&:value)
      elapsed = now - start
      report("guest requests", samples.first)
      report("publish + retry", samples.drop(1).flatten)
      verify
      puts "Mixed run: %.2fs, %.1f published posts/s" % [elapsed, 80 / elapsed]
      checkpoint
      puts "Database: #{BoardUsage.new.database} bytes"
      puts File.read("/proc/self/status")[/^VmHWM:.+$/] if File.readable?("/proc/self/status")
      index = postgres? ? "GIN" : "FTS5"
      puts "PASS: receipts, counts, restricted search, #{index}, foreign keys and index integrity"
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    def db = ApplicationRecord.connection
    def postgres? = db.adapter_name == "PostgreSQL"

    def checkpoint
      db.execute("PRAGMA wal_checkpoint(TRUNCATE)") unless postgres?
    end

    def prepare
      BoardSetting.current.update!(posts_per_minute: 100)
      @writers = 2.times.map do |index|
        Member.create!(name: "Writer#{index}", email_less_status: "active", password: SecureRandom.hex(16))
      end
      readers = Member.insert_all!((1..248).map { |i| { name: "Reader#{i}" } }).rows.flatten
      hidden = Forum.last
      hidden.update!(access_mode: "staff")
      ids = Forum.visible_to(nil).where(id: ForumAccess.new(@writers.first).ids_for(:reply)).order(:id).ids
      raise "Need a public forum where members can reply" if ids.empty?
      topics = Topic.insert_all!(500.times.map do |i|
        { forum_id: i == 499 ? hidden.id : ids[i % ids.size], title: "Club outing number #{i}" }
      end).rows.flatten
      @topic = topics.first
      @forum = ids.first
      10_000.times.each_slice(250) do |part|
        Post.insert_all!(part.map do |i|
          text = i >= 9980 ? "staffonlymarker" : "foothills"
          { member_id: readers[i % readers.size], topic_id: topics[i / 20],
            body: "Note #{i}. " + ("Hiking in the #{text} with friends. Did you get a chance to check the local trail map? " * 4) }
        end)
      end
      PostSearch::Index.rebuild!
      checkpoint
    end

    def read
      client = Rack::MockRequest.new(Rails.application)
      paths = ["/", "/forums/#{@forum}", "/topics/#{@topic}", "/search?q=foothills", "/members"]
      (paths * 8).map do |path|
        start = now
        response = client.get("https://#{ENV.fetch('RUBYBOARD_HOST')}#{path}", "HTTP_HOST" => ENV.fetch("RUBYBOARD_HOST"), "REMOTE_ADDR" => "127.0.0.1")
        raise "Unexpected #{path} response: #{response.status}" unless response.status == 200 &&
          response.body.include?("RubyBoard") && !response.body.include?("staffonlymarker")
        now - start
      end
    end

    def write(index)
      40.times.map do |i|
        start = now
        Rails.application.executor.wrap do
          ForumAccess.with_request_cache do
            author = @writers.fetch(index - 1)
            input = { body: "quartztrail writer #{index} message #{i}", submission_key: SecureRandom.uuid }
            publish = -> { Composition.new(author, Topic.find(@topic), input).publish! }
            post = publish.call
            raise "Duplicate or missing reply" unless post && post.id == publish.call&.id
          end
        end
        now - start
      end
    end

    def report(name, samples)
      samples.sort!
      puts "%s: %d, p50 %.1f ms, p95 %.1f ms" % [name, samples.size,
        samples[(samples.size * 0.5).ceil - 1] * 1000, samples[(samples.size * 0.95).ceil - 1] * 1000]
    end

    def verify
      raise "Lost or duplicate writes" unless Post.count == 10_080 && Submission.count == 80 &&
        Post.where(topic_id: @topic).count == 100
      { "quartztrail" => 80, "staffonlymarker" => 0, "foothills" => 9980 }.each do |term, expected|
        raise "Wrong result count for #{term}" unless PostSearch.new(nil, q: term).count == expected
      end
      postgres? ? verify_postgres : verify_sqlite
    end

    def verify_sqlite
      db.execute("INSERT INTO post_search_index(post_search_index) VALUES ('integrity-check')")
      raise "Orphan records" unless db.execute("PRAGMA foreign_key_check").empty?
      raise "Database corruption" unless db.select_value("PRAGMA integrity_check") == "ok"
    end

    def verify_postgres
      raise "An unvalidated foreign key was found" if db.select_value(<<~SQL)
        SELECT EXISTS (SELECT 1 FROM pg_constraint
          WHERE connamespace = 'public'::regnamespace AND contype = 'f' AND NOT convalidated)
      SQL
      indexed = db.select_value("SELECT COUNT(*) FROM post_search_index")
      mismatches = db.select_value(<<~SQL)
        SELECT COUNT(*) FROM posts
        JOIN topics ON topics.id = posts.topic_id
        LEFT JOIN post_search_index ON post_search_index.post_id = posts.id
        WHERE post_search_index.title IS DISTINCT FROM topics.title
          OR post_search_index.body IS DISTINCT FROM COALESCE(posts.subject || ' ', '') || posts.body
      SQL
      raise "Post search index disagrees with visible post data" unless indexed == Post.count && mismatches.zero?

      query = "SELECT COUNT(*) FROM post_search_index WHERE document @@ to_tsquery('simple', 'staffonlymarker:*')"
      db.transaction do
        db.execute("SET LOCAL enable_seqscan = off")
        plan = db.select_values("EXPLAIN (COSTS OFF) #{query}").join("\n")
        raise "PostgreSQL did not use the GIN index" unless plan.include?("Bitmap Index Scan on post_search_document")
        raise "GIN search missed indexed restricted posts" unless db.select_value(query) == 20
      end
    end
  end
end
