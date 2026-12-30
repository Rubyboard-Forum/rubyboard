require "date"
require "digest"
require "set"
require_relative "native_member_fingerprints"
require_relative "native_discussion_links"
require_relative "native_post_identity"

module BoardMove
  # Historical SMF board visits, crawler aggregates and subscription logs.
  # A board visit is not a mark-read operation on individual topics.
  class SmfHistoryDetails
    BOARD_READ = "smf_board_read".freeze
    SUBSCRIPTION = "smf_subscription_history".freeze
    SPIDER = "smf_spider_stat".freeze
    BINDING = "smf_detail_binding".freeze
    KINDS = [BOARD_READ, SUBSCRIPTION, SPIDER].freeze
    SMF = %w[smf20 smf21].freeze
    BOARD_FIELDS = %w[id_member id_board id_msg].freeze
    SUB_FIELDS = %w[id_sublog id_subscribe id_member old_id_group start_time end_time status payments_pending reminder_sent].freeze
    SPIDER_FIELDS = %w[stat_date id_spider page_hits last_seen].freeze
    PAGE = 250

    def self.validate!(row)
      data = row.fetch("data")
      refs = row.fetch("original")
      valid = SMF.include?(row["engine"]) && !row.key?("expires") && case row["kind"]
      when BOARD_READ
        row["table"] == "log_boards" && data.keys.sort == (BOARD_FIELDS + ["anchor"]).sort &&
          id?(data["id_member"]) && id?(data["id_board"]) && uint?(data["id_msg"], 32) &&
          uint?(data["anchor"], 32) && data["anchor"] <= data["id_msg"] &&
          row["time"] == 0 && refs == board_references(data)
      when SUBSCRIPTION
        row["table"] == "log_subscribed" && data.keys.sort == SUB_FIELDS.sort &&
          id?(data["id_sublog"]) && uint?(data["id_sublog"], 32) && row["id"] == data["id_sublog"] &&
          uint?(data["id_subscribe"], 24) && %w[id_member start_time end_time].all? { |key| int?(data[key], 32) } &&
          int?(data["old_id_group"], 16) && %w[status payments_pending reminder_sent].all? { |key| int?(data[key], 8) } &&
          row["time"] == [data["start_time"], 0].max &&
          refs == (data["id_member"].positive? ? { "member" => data["id_member"] } : {})
      when SPIDER
        row["table"] == "log_spider_stats" && data.keys.sort == SPIDER_FIELDS.sort && refs.empty? &&
          data["stat_date"].is_a?(String) && /\A\d{4}-\d{2}-\d{2}\z/.match?(data["stat_date"]) &&
          uint?(data["id_spider"], 16) && uint?(data["last_seen"], 32) &&
          (row["engine"] == "smf20" ? uint?(data["page_hits"], 16) : int?(data["page_hits"], 32)) &&
          row["time"] == data["last_seen"]
      end
      raise Invalid, "Invalid native SMF historical detail" unless valid
      row
    end

    def self.validate_binding!(row)
      data = row.fetch("data")
      unless row["kind"] == BINDING && row["table"] == BINDING && ENGINES.include?(row["engine"]) &&
          row["original"] == {} && row["time"] == 0 && !row.key?("expires") &&
          data.keys.sort == %w[installed kind record_id signature] &&
          [BOARD_READ, SUBSCRIPTION].include?(data["kind"]) && id?(data["record_id"]) &&
          (data["installed"].nil? || data["kind"] == BOARD_READ && uint?(data["installed"], 32)) &&
          data["signature"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(data["signature"])
        raise Invalid, "Invalid native SMF historical owner binding"
      end
    end

    def self.board_references(data)
      refs = { "member" => data.fetch("id_member"), "forum" => data.fetch("id_board") }
      refs["post"] = data["anchor"] if data.fetch("anchor").positive?
      refs
    end

    def self.id?(value) = value.is_a?(Integer) && value.between?(1, 2**63 - 1)
    def self.uint?(value, bits) = value.is_a?(Integer) && value.between?(0, 2**bits - 1)
    def self.int?(value, bits) = value.is_a?(Integer) && value.between?(-(2**(bits - 1)), 2**(bits - 1) - 1)

    # Reordering discussions can give a previously unseen post a lower new
    # ID than the mapped source anchor. Stop before the first such post.
    # An anchor missing from the original board is not inferred.
    class Frontier
      def initialize(pairs)
        @pairs = pairs.sort_by(&:last)
        @old = @pairs.map(&:first).to_set
        maximum = 0
        @maxima = @pairs.map { |source, _| maximum = [maximum, source].max }
        @valid = @old.size == @pairs.size && @pairs.map(&:last).uniq.size == @pairs.size
      end

      def through(anchor)
        return unless @valid && @old.include?(anchor)
        index = @maxima.bsearch_index { |value| value > anchor } || @pairs.size
        @pairs[index - 1] if index.positive?
      end
    end

    def initialize(db, engine)
      @db, @engine = db, engine
      @proofs = {}
      @schema = {}
      @suppressed = Set.new
      @members = NativeMemberFingerprints.new(db, engine)
      @forums = NativeDiscussionLinks.new(db, engine, issue: ->(*) {})
      @posts = NativePostIdentity.new(db, engine)
      @member_signatures, @forum_signatures, @post_signatures = {}, {}, {}
    end

    def export(package, links:)
      return [] unless SMF.include?(@engine)
      tables = []
      if BoardMove.preserve_board_reads?
        package.history_key
        boards = board_posts(links)
        count = capture(package, "log_boards", BOARD_FIELDS, %w[id_member id_board], BOARD_READ, links) do |fields, index|
          member, board, mark = fields.values_at(*BOARD_FIELDS)
          unless self.class.id?(member) && self.class.id?(board) && self.class.uint?(mark, 32)
            next
          end
          next if @suppressed.include?([member, board])
          included = links["member"].include?(member) && links["forum"].include?(board)
          next unless included
          posts = boards.fetch(board, [])
          first_later = posts.bsearch_index { |id| id > mark } || posts.size
          anchor = first_later.positive? ? posts[first_later - 1] : 0
          data = fields.merge("anchor" => anchor)
          { "id" => index, "time" => 0, "data" => data }.merge(self.class.board_references(data))
        end
        tables << "log_boards" if count.positive? || @suppressed.any?
      end
      if BoardMove.preserve_subscriptions?
        package.history_key
        count = capture(package, "log_subscribed", SUB_FIELDS, ["id_sublog"], SUBSCRIPTION, links) do |fields, _|
          member = fields["id_member"]
          next unless fields["start_time"].is_a?(Integer)
          row = { "id" => fields["id_sublog"], "time" => [fields["start_time"], 0].max, "data" => fields }
          row["member"] = member if self.class.id?(member)
          row
        end
        tables << "log_subscribed" if count.positive?
      end
      if BoardMove.preserve_crawlers?
        package.history_key
        count = capture(package, "log_spider_stats", SPIDER_FIELDS, %w[stat_date id_spider], SPIDER, links) do |fields, index|
          { "id" => index, "time" => fields["last_seen"], "data" => fields }
        end
        tables << "log_spider_stats" if count.positive?
      end
      tables
    end

    def register_binding(row)
      key = [row.fetch("origin"), row.dig("data", "kind"), row.dig("data", "record_id")]
      raise Invalid, "Duplicate or mismatched SMF historical detail binding" if row["engine"] != @engine || @proofs.key?(key)
      @proofs[key] = row.fetch("data")
    end

    def retained(row, links:, issue:)
      return row if row["kind"] == SPIDER
      return row.except(*HistoryRecord::LINKS) unless row["member"]
      proof = @proofs[row.values_at("origin", "kind", "id")]
      present = row.slice(*HistoryRecord::LINKS).all? { |key, id| links.fetch(key).include?(id) }
      valid = present && proof && signature(row) == proof["signature"]
      if row["kind"] == BOARD_READ && SMF.include?(@engine)
        if valid
          current = native_marks(row)
          installed = proof["installed"]
          valid = installed.nil? ? current.empty? : current == [[installed]]
          @suppressed.add(row.values_at("member", "forum")) if valid && !installed.nil?
        elsif proof
          # Never treat a stale native row left by a reused account or
          # board as newly authorized reading progress for that identity.
          @suppressed.add(row.values_at("member", "forum"))
        end
      end
      return row if valid
      issue.call(row["kind"], row["id"], "Original retained without links to changed or excluded native identities")
      row.except(*HistoryRecord::LINKS)
    end

    def signature(row)
      member, forum, post = row.values_at("member", "forum", "post")
      return unless member
      owner = @member_signatures.fetch(member) { @member_signatures[member] = @members.fetch([member])[member] }
      return unless owner
      if row["kind"] == BOARD_READ
        return unless forum
        board = @forum_signatures.fetch(forum) { @forum_signatures[forum] = @forums.identities("forum", [forum]).dig(forum, 0) }
        return unless board
        if post
          return unless post_board(post) == forum
          post_identity = @post_signatures.fetch(post) { @post_signatures[post] = @posts.capture(post) }
          return unless post_identity
        end
      end
      Digest::SHA256.hexdigest(JSON.generate([row.values_at("member", "forum", "post"), owner, board, post_identity]))
    end

    def native_marks(row, lock: false)
      return [] unless SMF.include?(@engine) && row["member"] && row["forum"] && complete?("log_boards", BOARD_FIELDS)
      @db.query(<<~SQL).rows
        SELECT id_msg FROM {prefix}log_boards
        WHERE id_member=#{Integer(row["member"])} AND id_board=#{Integer(row["forum"])} #{"FOR UPDATE" if lock}
      SQL
    end

    def complete?(table, fields)
      return false unless @db.table_names.include?(table)
      @schema[table] ||= @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.map(&:first)
      (fields - @schema.fetch(table)).empty?
    end

    def post_table
      return %w[messages id_msg id_board approved] if SMF.include?(@engine)
      return %w[posts pid fid visible] if @engine == "mybb18"
      %W[posts post_id forum_id #{@engine == "phpbb30" ? "post_approved" : "post_visibility"}]
    end

    def post_board(id)
      table, key, board, visible = post_table
      rows = @db.query("SELECT #{board} FROM {prefix}#{table} WHERE #{key}=#{Integer(id)} AND #{visible}=1").rows
      rows.first.first if rows.one?
    end

    private

    def board_posts(links)
      result = Hash.new { |hash, key| hash[key] = [] }
      links.fetch("post").each_slice(PAGE) do |page|
        @db.query("SELECT id_msg,id_board FROM {prefix}messages WHERE id_msg IN (#{page.map { |id| Integer(id) }.join(',')}) AND approved=1").rows.each do |post, board|
          result[board] << post if links["forum"].include?(board)
        end
      end
      result.each_value(&:sort!)
      result
    end

    def capture(package, table, fields, keys, kind, links)
      return 0 unless @db.table_names.include?(table)
      unless complete?(table, fields)
        package.add("issue", kind: kind, id: 0, reason: "Incomplete native SMF historical table")
        return 0
      end
      origin = SecureRandom.hex(16)
      previous = nil
      seen = accepted = omitted = 0
      total = @db.query("SELECT COUNT(*) FROM {prefix}#{table}").rows.dig(0,0)
      names = fields.map { |key| key == "stat_date" ? "CAST(stat_date AS CHAR)" : key }.join(",")
      order = keys.map { |key| key == "stat_date" ? "CAST(stat_date AS CHAR)" : key }.join(",")
      loop do
        condition = previous ? "WHERE (#{order}) > (#{previous.map { |value| literal_key(value) }.join(',')})" : ""
        rows = @db.query("SELECT #{names} FROM {prefix}#{table} #{condition} ORDER BY #{order} LIMIT #{PAGE}").rows
        rows.each do |values|
          data = fields.zip(values).to_h
          cursor = data.values_at(*keys)
          raise Invalid, "Ambiguous native SMF historical record key" if previous && (previous <=> cursor) != -1
          previous = cursor
          seen += 1
          begin
            record = yield(data, seen)
            if record
              row = HistoryRecord.build(record.merge("kind" => kind, "table" => table), engine: @engine, origin: origin)
              retained = HistoryRecord.remap(row) { |key, value| value if links.fetch(key).include?(value) }
              raise Invalid, "SMF detail refused" unless package.add_history(retained, preserved: true)
              accepted += 1
            else
              omitted += 1
            end
          rescue Invalid
            omitted += 1
          end
        end
        break if rows.size < PAGE
      end
      raise Invalid, "Incomplete native SMF historical record scan" unless seen == total
      package.add("issue", kind: kind, id: 0, reason: "#{omitted} native rows omitted or already preserved") if omitted.positive?
      accepted
    end

    def literal_key(value)
      return value.to_s if value.is_a?(Integer)
      return "CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4)" if value.is_a?(String)
      raise Invalid, "Invalid native SMF historical key"
    end

    # Native-target writer. Store immutable evidence for every supported
    # profile; only freshly mapped, unambiguous SMF destinations get a
    # live board-visit row on explicit operator selection.
    class Writer
      attr_reader :approval_input

      def initialize(db, engine, store, issue:)
        @db, @engine, @store, @issue = db, engine, store, issue
        @details = SmfHistoryDetails.new(db, engine)
        @restore = SMF.include?(engine) && BoardMove.restore_board_reads?
        @pending, @frontiers = [], {}
        @seq = 0
        @decisions = Digest::SHA256.new
      end

      def add(row, accounts:, forums:, posts:)
        mapped = HistoryRecord.remap(row) do |key, id|
          next if key == "member" && accounts.guest?("author" => id)
          { "member" => accounts.ids, "forum" => forums, "post" => posts }.fetch(key, {})[id]
        end
        if row["kind"] == BOARD_READ
          equivalent = nil
          if row["post"] && mapped["forum"] && mapped["post"]
            equivalent = frontier(mapped["forum"], posts).through(row["post"])
            equivalent ? mapped["post"] = equivalent.last : mapped.delete("post")
          end
          @pending << [mapped, equivalent&.first]
        else
          retain(mapped, nil)
        end
      end

      def finish
        frequencies = @pending.map { |row, _| row.values_at("member", "forum") }.tally
        @pending.each do |row, source_anchor|
          member, forum, post = row.values_at("member", "forum", "post")
          marker = post || (0 if row.dig("data", "id_msg").zero?)
          installed = nil
          if @restore && member && forum && marker && frequencies[[member, forum]] == 1 && @details.signature(row) &&
              @details.complete?("log_boards", BOARD_FIELDS)
            @db.require_transactional!(["log_boards"]) unless @transactional
            @transactional = true
            if @details.native_marks(row, lock: true).empty?
              @db.insert("log_boards", id_member: member, id_board: forum, id_msg: marker)
              raise Invalid, "Native board visit could not be verified" unless @details.native_marks(row) == [[marker]]
              installed = marker
            end
          end
          if @restore && installed.nil?
            @issue.call(BOARD_READ, row["id"], "Original board visit retained privately without replacing native read state")
          end
          @decisions.update(JSON.generate([row["origin"], row["id"], source_anchor, !installed.nil?]))
          retain(row, installed)
        end
        @approval_input = [@restore, @decisions.hexdigest]
      end

      private

      def frontier(forum, posts)
        @inverse ||= posts.invert
        @frontiers[forum] ||= begin
          table, key, column, visible = @details.post_table
          ids = @db.query("SELECT #{key} FROM {prefix}#{table} WHERE #{column}=#{Integer(forum)} AND #{visible}=1 ORDER BY #{key}").rows.flatten
          pairs = ids.map { |id| [@inverse[id], id] }
          Frontier.new(pairs.all? { |old, _| old } ? pairs : [])
        end
      end

      def retain(row, installed)
        if row["member"]
          signature = @details.signature(row)
          if signature
            @seq += 1
            proof = { "kind" => BINDING, "table" => BINDING, "id" => @seq, "time" => 0,
              "data" => { "kind" => row["kind"], "record_id" => row["id"], "signature" => signature, "installed" => installed } }
            @store.append(HistoryRecord.build(proof, engine: @engine, origin: row["origin"]))
          else
            @issue.call(row["kind"], row["id"], "Historical detail retained without an unverified native account or board link")
            row = row.except(*HistoryRecord::LINKS)
          end
        end
        @store.append(row)
      end
    end
  end
end
