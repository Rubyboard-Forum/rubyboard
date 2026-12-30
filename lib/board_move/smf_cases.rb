require "set"
require_relative "native_post_identity"

module BoardMove
  # Queue membership and warning notices are private evidence. Native queue
  # rows have no primary key and a notice does not itself identify a member.
  class SmfCases
    QUEUE = "smf_approval_queue".freeze
    NOTICE = "smf_warning_notice".freeze
    BINDING = "smf_case_post_binding".freeze
    KINDS = [QUEUE, NOTICE].freeze
    PROFILES = %w[smf20 smf21].freeze
    QUEUE_FIELDS = %w[id_msg id_attach id_event].freeze
    NOTICE_FIELDS = %w[id_notice subject body].freeze
    PAGE = 250

    def self.validate!(row)
      data = row.fetch("data")
      refs = row.fetch("original")
      valid = PROFILES.include?(row["engine"]) && row["time"] == 0 && !row.key?("expires") && case row["kind"]
      when QUEUE
        row["table"] == "approval_queue" && data.keys.sort == QUEUE_FIELDS.sort &&
          uint?(data["id_msg"], 32) && uint?(data["id_attach"], 32) && uint?(data["id_event"], 16) &&
          (refs.empty? || (direct_post?(data) && refs == { "post" => data["id_msg"] }))
      when NOTICE
        row["table"] == "log_member_notices" && refs.empty? && data.keys.sort == NOTICE_FIELDS.sort &&
          uint?(data["id_notice"], 24) && data["id_notice"].positive? && row["id"] == data["id_notice"] &&
          text?(data["subject"], 1020) && data["subject"].length <= 255 && text?(data["body"], 4 * 65_535) && data["body"].length <= 65_535
      end
      raise Invalid, "Invalid SMF queue or warning notice evidence" unless valid
      row
    end

    def self.validate_binding!(row)
      data = row.fetch("data")
      unless row["kind"] == BINDING && row["table"] == BINDING && ENGINES.include?(row["engine"]) &&
          row["original"].empty? && row["time"] == 0 && !row.key?("expires") && data.keys.sort == %w[post_id signature] &&
          HistoryRecord.id?(data["post_id"]) && data["signature"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(data["signature"])
        raise Invalid, "Invalid SMF queue post binding"
      end
      row
    end

    def self.uint?(value, bits) = value.is_a?(Integer) && value.between?(0, 2**bits - 1)

    def self.text?(value, bytes)
      value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
        !value.include?("\0") && value.bytesize <= bytes
    end

    def self.direct_post?(data)
      data["id_msg"].to_i.positive? && data["id_attach"] == 0 && data["id_event"] == 0
    end

    def initialize(db, engine)
      @db, @engine = db, engine
      @bindings = {}
      @seen = Set.new
      @post_identity = NativePostIdentity.new(db, engine)
      @post_signatures = {}
    end

    # Use the same origin as the normal native warning and pending/removed
    # history adapter. This permits an offline join by the original IDs even
    # when the actual post, attachment, event or warning no longer exists.
    def export(package, origin:, posts:, issue:)
      return [] unless PROFILES.include?(@engine) && BoardMove.preserve_smf_cases?
      package.history_key
      captured = []
      if available?("approval_queue", { "id_msg" => :int, "id_attach" => :int, "id_event" => :smallint }, issue)
        count = each_queue do |data, id|
          row = { "kind" => QUEUE, "table" => "approval_queue", "id" => id, "time" => 0, "data" => data }
          if self.class.direct_post?(data)
            row["post"] = data["id_msg"]
          end
          native = HistoryRecord.build(row, engine: @engine, origin: origin)
          native.delete("post") unless posts.include?(native["post"])
          raise Invalid, "SMF approval queue evidence omitted" unless package.add_history(native, preserved: true)
        end
        captured << "approval_queue" if count.positive?
      end
      if available?("log_member_notices", { "id_notice" => :mediumint, "subject" => "varchar(255)", "body" => "text" }, issue)
        count = each_notice do |data|
          row = { "kind" => NOTICE, "table" => "log_member_notices", "id" => data["id_notice"], "time" => 0, "data" => data }
          native = HistoryRecord.build(row, engine: @engine, origin: origin)
          raise Invalid, "SMF warning notice evidence omitted" unless package.add_history(native, preserved: true)
        end
        captured << "log_member_notices" if count.positive?
      end
      captured
    end

    def register_binding(row)
      key = row.values_at("origin", "id")
      raise Invalid, "Duplicate or mismatched SMF queue binding" if row["engine"] != @engine || @bindings.key?(key)
      @bindings[key] = row.fetch("data")
    end

    def retained(row, posts:, issue:)
      unique!(row)
      return row unless row["kind"] == QUEUE && row["post"]
      binding = @bindings[row.values_at("origin", "id")]
      post = row["post"]
      if binding && posts.include?(post) && binding["post_id"] == post && signature(post) == binding["signature"]
        return row
      end
      issue.call(QUEUE, row["id"], "Original queue entry retained without a verified current post link")
      row.except("post")
    end

    def write(row, posts:, store:, issue:)
      unique!(row)
      mapped = HistoryRecord.remap(row) { |key, id| posts[id] if key == "post" }
      if row["post"]
        post = mapped["post"]
        digest = signature(post) if post
        if digest
          binding = { "kind" => BINDING, "table" => BINDING, "id" => row["id"], "time" => 0,
            "data" => { "post_id" => post, "signature" => digest } }
          store.append(HistoryRecord.build(binding, engine: @engine, origin: row.fetch("origin")))
        else
          mapped.delete("post")
          issue.call(QUEUE, row["id"], "Original queue entry retained without a verified destination post link")
        end
      end
      store.append(mapped)
    end

    private

    def unique!(row)
      raise Invalid, "Duplicate SMF case record" unless @seen.add?(row.values_at("origin", "kind", "id"))
    end

    def signature(post) = @post_signatures.fetch(post) { @post_signatures[post] = @post_identity.capture(post) }

    def available?(table, fields, issue)
      unless @db.table_names.include?(table)
        issue.call("smf_cases", 0, "SMF #{table} unavailable in this source")
        return false
      end
      columns = @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.to_h { |name, type, *_| [name, type] }
      unless fields.all? { |name, type| valid_column?(columns[name], type) }
        raise Invalid, "Unsupported SMF #{table} columns"
      end
      true
    end

    def valid_column?(actual, type)
      if type.is_a?(Symbol)
        actual.is_a?(String) && /\A#{type}(?:\(\d+\))? unsigned\z/.match?(actual)
      else
        actual == type
      end
    end

    def each_queue
      expected = @db.query("SELECT COUNT(*) FROM {prefix}approval_queue").rows.first.first
      count = 0
      last = nil
      loop do
        where = last ? "WHERE (id_msg,id_attach,id_event) > (#{last.join(',')})" : ""
        rows = @db.query(<<~SQL).rows
          SELECT id_msg,id_attach,id_event,COUNT(*) FROM {prefix}approval_queue #{where}
          GROUP BY id_msg,id_attach,id_event ORDER BY id_msg,id_attach,id_event LIMIT #{PAGE}
        SQL
        rows.each do |msg, attach, event, copies|
          triple = [msg, attach, event]
          unless self.class.uint?(msg, 32) && self.class.uint?(attach, 32) && self.class.uint?(event, 16) &&
              copies.is_a?(Integer) && copies.positive? && count + copies <= expected && (!last || (triple <=> last).positive?)
            raise Invalid, "Invalid SMF approval queue row"
          end
          data = QUEUE_FIELDS.zip(triple).to_h
          copies.times do
            count += 1
            yield data, count
          end
          last = triple
        end
        break if rows.size < PAGE
      end
      raise Invalid, "Incomplete SMF approval queue evidence" unless count == expected
      count
    end

    def each_notice
      expected = @db.query("SELECT COUNT(*) FROM {prefix}log_member_notices").rows.first.first
      count = 0
      last = nil
      loop do
        where = last ? "WHERE id_notice>#{last}" : ""
        rows = @db.query("SELECT id_notice,subject,body FROM {prefix}log_member_notices #{where} ORDER BY id_notice LIMIT 32").rows
        rows.each do |id, subject, body|
          unless self.class.uint?(id, 24) && id.positive? && (!last || id > last) && count < expected
            raise Invalid, "Invalid SMF warning notice ID"
          end
          yield NOTICE_FIELDS.zip([id, subject, body]).to_h
          count += 1
          last = id
        end
        break if rows.size < 32
      end
      raise Invalid, "Incomplete SMF warning notice evidence" unless count == expected
      count
    end
  end
end
