require "digest"
require "set"
require_relative "native_member_fingerprints"
require_relative "native_post_identity"

module BoardMove
  # Original member and topic IDs remain evidence. Live votes use verified
  # mapped IDs, and a protected receipt links each restored vote to its owner.
  class NativeTopicRatings
    KIND = "topic_rating".freeze
    BINDING = "topic_rating_binding".freeze
    LIMIT = 65_535
    COUNTS = %i[inserted matched conflicts skipped].freeze

    def self.validate_binding!(row)
      data = row.fetch("data")
      unless row["table"] == BINDING && ENGINES.include?(row["engine"]) && row["original"] == {} &&
          row["time"] == 0 && !row.key?("expires") && data.keys.sort == %w[record_id signature vote] &&
          HistoryRecord.id?(data["record_id"]) && data["signature"].is_a?(String) &&
          /\A[a-f0-9]{64}\z/.match?(data["signature"]) &&
          (data["vote"].nil? || row["engine"] == "mybb18" && HistoryRecord.id?(data["vote"]))
        raise Invalid, "Invalid protected topic rating identity"
      end
    end

    def initialize(db, engine)
      @db, @engine = db, engine
      @owners = NativeMemberFingerprints.new(db, engine)
      @posts = NativePostIdentity.new(db, engine)
      @owner_ids, @topic_ids, @columns = {}, {}, {}
      @bindings, @suppressed_pairs, @suppressed_ids = {}, Set.new, Set.new
    end

    def mybb? = @engine == "mybb18"

    def signature(row)
      member, topic = row.values_at("member", "topic")
      return unless HistoryRecord.id?(member) && HistoryRecord.id?(topic)
      owner = @owner_ids.fetch(member) { @owner_ids[member] = owner_identity(member) }
      target = @topic_ids.fetch(topic) { @topic_ids[topic] = topic_identity(topic) }
      return unless owner && target
      Digest::SHA256.hexdigest(JSON.generate([@engine, member, topic, owner, target]))
    end

    # The stock installer uses an empty binary IP value. Do not select or
    # copy the native IP column. Guest rows cannot be attributed or restored.
    def available?
      columns?("threadratings", %w[rid tid uid rating ipaddress]) && columns?("threads", %w[tid numratings totalratings])
    end

    def votes(topic, member: nil, lock: false)
      return [] unless @db.table_names.include?("threadratings")
      return unless columns?("threadratings", %w[rid tid uid rating])
      rows = @db.query(<<~SQL).rows
        SELECT rid,uid,rating FROM {prefix}threadratings WHERE tid=#{Integer(topic)}
        #{"AND uid=#{Integer(member)}" if member} ORDER BY rid LIMIT #{member ? 2 : LIMIT + 1} #{"FOR UPDATE" if lock}
      SQL
      rows
    end

    def topic_author(topic)
      @topic_ids.fetch(topic) { @topic_ids[topic] = topic_identity(topic) }&.last
    end

    def register_binding(row)
      key = [row.fetch("origin"), row.dig("data", "record_id")]
      raise Invalid, "Duplicate or mismatched topic rating binding" if row["engine"] != @engine || @bindings.key?(key)
      @bindings[key] = row.fetch("data")
    end

    def retained(row, links:, issue:)
      return row.except("member", "topic") unless row["member"] && row["topic"]
      proof = @bindings[row.values_at("origin", "id")]
      pair = row.values_at("topic", "member")
      included = links["topic"].include?(pair.first) && links["member"].include?(pair.last)
      if included && proof && signature(row) == proof["signature"]
        return row unless mybb?
        expected = proof["vote"] ? [[proof["vote"], pair.last, row.dig("data", "rating")]] : []
        if votes(pair.first, member: pair.last) == expected
          @suppressed_ids.add([proof["vote"], *pair]) if proof["vote"]
          return row
        end
        # A newly cast or changed native vote is authoritative. The original
        # is still carried as evidence, without permission to re-create it.
      elsif mybb? && proof
        @suppressed_pairs.add(pair)
      end
      issue.call(KIND, row["id"], "Original rating retained privately without current vote association")
      row.except("member", "topic")
    end

    def suppress?(table, fields)
      table == "threadratings" && (@suppressed_pairs.include?(fields.values_at("tid", "uid")) ||
        @suppressed_ids.include?(fields.values_at("rid", "tid", "uid")))
    end

    # Production writes allocate new topics. A pre-existing rating on one
    # of those numeric IDs is an orphan, never a genuine prior vote there.
    def reject_orphan_votes!(topics)
      return unless mybb? && BoardMove.restore_topic_ratings? && columns?("threadratings", ["tid"])
      @db.require_transactional!(["threadratings"])
      topics.each_slice(250) do |page|
        rows = @db.query("SELECT 1 FROM {prefix}threadratings WHERE tid IN (#{page.map { |id| Integer(id) }.join(',')}) LIMIT 1 FOR UPDATE").rows
        raise Invalid, "Pre-existing rating refers to a newly allocated topic ID. Inspect orphan native ratings" if rows.any?
      end
    end

    def transactional!
      @db.require_transactional!(%w[threadratings threads])
    end

    def locked_thread(topic)
      rows = @db.query("SELECT numratings,totalratings FROM {prefix}threads WHERE tid=#{Integer(topic)} FOR UPDATE").rows
      rows.first if rows.one?
    end

    def insert(topic, member, score)
      id = @db.query("INSERT INTO {prefix}threadratings (tid,uid,rating,ipaddress) VALUES (#{Integer(topic)},#{Integer(member)},#{Integer(score)},X'')").last_insert_id
      raise Invalid, "Native rating unexpectedly contains address data" unless @db.query("SELECT OCTET_LENGTH(ipaddress) FROM {prefix}threadratings WHERE rid=#{Integer(id)}").rows == [[0]]
      id
    end

    def recount(topic, count, sum)
      @db.update("threads", "tid", topic, numratings: count, totalratings: sum)
      raise Invalid, "Native rating count could not be verified" unless locked_thread(topic) == [count, sum]
    end

    private

    def owner_identity(member)
      table, fields = if @engine.start_with?("smf")
        ["members", %w[id_member date_registered member_name]]
      elsif mybb?
        ["users", %w[uid regdate username]]
      else
        ["users", %w[user_id user_regdate username]]
      end
      @owners.fetch([member])[member] if columns?(table, fields)
    end

    # Bind topic and actual first published post together. Titles, counters,
    # reply times and board moves do not change the identity of the topic.
    def topic_identity(topic)
      tuple = if @engine.start_with?("smf")
        %w[topics id_topic id_first_msg id_member_started id_board messages id_msg id_topic id_member id_board]
      elsif mybb?
        %w[threads tid firstpost uid fid posts pid tid uid fid]
      else
        %w[topics topic_id topic_first_post_id topic_poster forum_id posts post_id topic_id poster_id forum_id]
      end
      table, key, first, author, board, post_table, post_key, post_topic, post_author, post_board = tuple
      return unless columns?(table, [key, first, author, board]) && columns?(post_table, [post_key, post_topic, post_author, post_board])
      rows = @db.query(<<~SQL).rows
        SELECT t.#{first}, t.#{author} FROM {prefix}#{table} t
        JOIN {prefix}#{post_table} p ON p.#{post_key}=t.#{first} AND p.#{post_topic}=t.#{key}
          AND p.#{post_author}=t.#{author} AND p.#{post_board}=t.#{board}
        WHERE t.#{key}=#{Integer(topic)}
      SQL
      return unless rows.one?
      post, starter = rows.first
      identity = @posts.capture(post)
      [identity, starter] if identity
    end

    def columns?(table, fields)
      @columns[table] ||= @db.table_names.include?(table) ? @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.map(&:first) : []
      (fields - @columns.fetch(table)).empty?
    end

    class Writer
      attr_reader :restoration, :approval_input

      def initialize(db, engine, store, issue:)
        @native = NativeTopicRatings.new(db, engine)
        @engine, @store, @issue = engine, store, issue
        @restore = @native.mybb? && BoardMove.restore_topic_ratings?
        @rows, @decisions = [], Digest::SHA256.new
        @counts = COUNTS.to_h { |key| [key, 0] }
        @sequence = 0
      end

      def add(row, accounts:, topics:)
        mapped = HistoryRecord.remap(row) do |key, id|
          if key == "member"
            accounts.ids[id] unless accounts.guest?("author" => id)
          elsif key == "topic"
            topics[id]
          end
        end
        @rows << mapped
      end

      def finish
        @enabled = @restore && @native.available?
        @native.transactional! if @enabled
        @rows.group_by { |row| row["topic"] }.each do |topic, rows|
          process_topic(topic, rows)
        end
        @restoration = @counts.dup.freeze if @restore
        @approval_input = [@restore, @decisions.hexdigest]
      end

      private

      def process_topic(topic, rows)
        pair_counts = rows.map { |row| row["member"] }.tally
        locked = @native.locked_thread(topic) if @enabled && topic
        baseline = @native.mybb? && topic ? @native.votes(topic, lock: @enabled) : []
        if @restore
          @decisions.update(JSON.generate([rows.first["original"]["topic"], locked, baseline&.map { |_, uid, score| [uid, score] }]))
        end
        complete = baseline && baseline.size <= LIMIT
        scores_valid = complete && baseline.all? { |rid, uid, score| HistoryRecord.id?(rid) && uid.is_a?(Integer) && uid >= 0 && valid_score?(score) }
        by_member = baseline.group_by { |_, member, _| member } if complete
        plans = rows.map do |row|
          member = row["member"]
          score = row.dig("data", "rating")
          signature = @native.signature(row)
          existing = by_member&.fetch(member, [])
          if !signature || pair_counts[member] != 1 || !valid_score?(score) || (@native.mybb? && @native.topic_author(topic) == member)
            status = pair_counts[member] > 1 && member ? :conflicts : :skipped
            # Duplicates remain distinct inert historical rows.
            signature = nil
          elsif !@native.mybb?
            status = :skipped
          elsif existing.nil? || existing.size > 1 || existing.one? && existing.first.last != score
            status = :conflicts
            signature = nil
          elsif @enabled && locked && scores_valid
            status = existing.empty? ? :inserted : :matched
          else
            status = :skipped
            signature = nil if existing.any?
          end
          [row, signature, status, existing&.first&.first]
        end
        count = baseline&.size || 0
        sum = scores_valid ? baseline.sum(&:last) : 0
        inserted = plans.select { |_, _, status, _| status == :inserted }
        if count + inserted.size > LIMIT || sum + inserted.sum { |row, _, _, _| row.dig("data", "rating") } > LIMIT
          plans.each { |plan| plan[2] = :skipped if plan[2] == :inserted || plan[2] == :matched }
          plans.each { |plan| plan[1] = nil if plan[2] == :skipped && plan[3] }
        end
        changed = false
        plans.each do |row, signature, status, existing_id|
          vote = nil
          if status == :inserted
            member = row.fetch("member")
            score = row.dig("data", "rating")
            vote = @native.insert(topic, member, score)
            raise Invalid, "Native rating could not be verified" unless @native.votes(topic, member: member, lock: true) == [[vote, member, score]]
            count += 1
            sum += score
            changed = true
          elsif status == :matched
            vote = existing_id
            changed = true
          end
          @counts[status] += 1
          @decisions.update(JSON.generate([row["origin"], row["id"], status, !signature.nil?]))
          if @restore && !%i[matched inserted].include?(status)
            @issue.call(KIND, row["id"], "Topic rating retained as history without creating or replacing a native vote")
          end
          retain(row, signature, vote)
        end
        if changed
          actual = @native.votes(topic, lock: true)
          raise Invalid, "Native rating rows changed during restore" unless actual.size == count && actual.sum(&:last) == sum
          @native.recount(topic, count, sum)
        end
      end

      def valid_score?(score) = score.is_a?(Integer) && score.between?(1, 5)

      def retain(row, signature, vote)
        if signature
          @sequence += 1
          proof = { "kind" => BINDING, "table" => BINDING, "id" => @sequence, "time" => 0,
            "data" => { "record_id" => row["id"], "signature" => signature, "vote" => vote } }
          @store.append(HistoryRecord.build(proof, engine: @engine, origin: row["origin"]))
        else
          row = row.except("member", "topic")
        end
        @store.append(row)
      end
    end
  end
end
