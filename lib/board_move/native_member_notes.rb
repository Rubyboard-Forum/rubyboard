require "set"
require_relative "member_notes"
require_relative "native_member_evidence"

module BoardMove
  # The native archive holds one encrypted record per note. It binds the
  # original to an inactive destination account and, when written to MyBB,
  # to the exact text that the member or staff can subsequently change.
  class NativeMemberNotes
    def initialize(db, engine)
      @db, @engine = db, engine
      @seen = Set.new
      @unchanged = Set.new
      @counts = {}
      @decisions = Digest::SHA256.new
    end

    def write(row, accounts:, store:, issue:)
      kind = row.fetch("kind")
      source = row.fetch("member")
      member = accounts.ids[source]
      raise Invalid, "No private note owner" if !member || accounts.guest?("author" => source)
      unique!(member, kind)
      owner = owners.disabled_account_proof(member)
      raise Invalid, "Cannot verify the disabled note owner" unless owner
      raise Invalid, "Prepare protected history for private notes" unless store

      body = row.dig("data", "text")
      applied = false
      if restore?(kind)
        counts = @counts[kind] ||= { inserted: 0, skipped: 0 }
        applied = install(member, kind, body)
        counts[applied ? :inserted : :skipped] += 1
      end
      unless applied
        issue.call(kind, source, "Private note kept in encrypted history only")
      end
      @decisions.update(JSON.generate([source, kind, applied]))
      record = row.merge("engine" => @engine, "kind" => MemberNotes::BINDING, "member" => member,
        "data" => { "engine" => row.fetch("engine"), "text" => body, "owner" => owner, "applied" => applied })
      store.append(record)
    end

    def restorations = @counts

    def approval_input
      return unless mybb? || @seen.any?
      [MemberNotes::KINDS.map { |kind| restore?(kind) }, @decisions.hexdigest]
    end

    def retained(row, members:, issue:)
      raise Invalid, "Private note profile mismatch" unless row.fetch("engine") == @engine
      member, kind, data = row.values_at("member", "table", "data")
      unique!(member, kind)
      unless members.include?(member) && owners.disabled_account_proof(member) == data["owner"]
        issue.call(kind, member, "Changed or excluded note owner. Protected original withheld")
        return
      end
      if mybb?
        current = read_one(member, kind)
        expected = data["applied"] ? data["text"] : ""
        unless current == expected
          issue.call(kind, member, "Native note changed or unavailable. Protected original withheld")
          return
        end
      end
      @unchanged.add([member, kind])
      row.merge("engine" => data.fetch("engine"), "kind" => kind, "data" => data.slice("text"))
    end

    def capture(package, members:, issue:)
      return unless mybb?
      requested = MemberNotes::KINDS.select { |kind| preserve?(kind) }
      return if requested.empty?
      package.history_key
      origin = SecureRandom.hex(16)
      requested.each do |kind|
        column = MemberNotes::COLUMNS.fetch(kind)
        unless columns.key?(column)
          issue.call(kind, 0, "MyBB note column unavailable")
          next
        end
        members.each_slice(50) do |page|
          ids = page.map { |id| Integer(id) }.join(",")
          @db.query(<<~SQL).rows.each do |id, body|
            SELECT uid,IF(OCTET_LENGTH(#{column})<=65535,#{column},NULL)
            FROM {prefix}users WHERE uid IN (#{ids}) AND OCTET_LENGTH(#{column})>0 ORDER BY uid
          SQL
            next if @unchanged.include?([id, kind])
            unless MemberNotes.valid_text?(body)
              issue.call(kind, id, "Invalid or oversized MyBB note. Review the stopped copy")
              next
            end
            record = MemberNotes.build(engine: @engine, origin: origin, original_id: id, member: id, kind: kind, body: body)
            package.add_history(record, preserved: true)
          end
        end
      end
    end

    private

    def mybb? = @engine == "mybb18"

    def owners
      @owners ||= NativeMemberEvidence.new(@db, @engine, nil, issue: nil)
    end

    def preserve?(kind)
      kind == MemberNotes::PAD ? BoardMove.preserve_notepads? : BoardMove.preserve_staff_notes?
    end

    def restore?(kind)
      return false unless mybb?
      kind == MemberNotes::PAD ? BoardMove.restore_notepads? : BoardMove.restore_staff_notes?
    end

    def unique!(member, kind)
      raise Invalid, "Duplicate protected note for member" unless @seen.add?([member, kind])
    end

    def columns
      @columns ||= @db.query(<<~SQL).rows.to_h { |name, *definition| [name, definition] }
        SELECT column_name,character_set_name,character_maximum_length,character_octet_length
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}users'
          AND column_name IN ('notepad','usernotes') AND data_type IN ('text','mediumtext','longtext','varchar')
      SQL
    end

    def read_one(member, kind)
      column = MemberNotes::COLUMNS.fetch(kind)
      return unless columns.key?(column)
      @db.query(<<~SQL).rows.dig(0, 0)
        SELECT IF(OCTET_LENGTH(#{column})<=65535,#{column},NULL) FROM {prefix}users WHERE uid=#{Integer(member)}
      SQL
    end

    def install(member, kind, body)
      column = MemberNotes::COLUMNS.fetch(kind)
      charset, chars, bytes = columns[column]
      return false unless charset && body.length <= chars && body.bytesize <= bytes
      return false if kind == MemberNotes::PAD && body.length > MemberNotes::MAX_MYBB_CHARS
      unless charset == "utf8mb4" || body.ascii_only?
        return false unless %w[utf8 utf8mb3].include?(charset) && !body.match?(/[\u{10000}-\u{10FFFF}]/)
      end
      return false unless read_one(member, kind) == ""

      @db.update("users", "uid", member, column => body)
      raise Invalid, "Native note changed during write" unless read_one(member, kind) == body
      true
    end
  end
end
