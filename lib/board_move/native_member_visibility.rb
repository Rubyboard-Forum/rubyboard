require "set"
require_relative "member_visibility"
require_relative "native_member_evidence"

module BoardMove
  class NativeMemberVisibility
    KIND = MemberVisibility::KIND

    def initialize(db, engine)
      @db, @engine = db, engine
      @defaults = MemberVisibility.private_defaults(engine)
      @table, @id, @email = case engine
      when "mybb18" then %w[users uid email]
      when "smf20", "smf21" then %w[members id_member email_address]
      else %w[users user_id user_email]
      end
      @seen = Set.new
    end

    # Fresh capture is opt-in. Never mistake a disabled destination account's
    # privacy defaults for choices made by the original owner.
    def capture(package, members:, issue:)
      return unless BoardMove.preserve_visibility?
      package.history_key
      unless readable?
        issue.call(KIND, 0, "Account visibility columns unavailable. Check the stopped copy")
        return
      end
      origin = SecureRandom.hex(16)
      omitted = 0
      members.each_slice(250) do |page|
        rows = read(page)
        page.each do |member|
          next if @seen.include?(member)
          placeholder, fields = rows[member]
          next if placeholder
          unless fields
            omitted += 1
            next
          end
          row = { "table" => KIND, "kind" => KIND, "time" => 0, "id" => member, "member" => member, "data" => fields }
          package.add_history(HistoryRecord.build(row, engine: @engine, origin: origin), preserved: true)
        end
      end
      issue.call(KIND, 0, "#{omitted} unavailable or invalid visibility records omitted") if omitted.positive?
    end

    # The transfer carries the old settings. The destination itself must
    # still be a private, disabled placeholder when we store or return them.
    def write(row, accounts:, store:)
      member = accounts.ids[row.fetch("member")]
      raise Invalid, "Missing visibility owner" unless member && !accounts.guest?("author" => row["member"])
      unique!(member)
      proof = proofs(accounts.ids.each_value)[member]
      raise Invalid, "Cannot verify private destination settings for visibility history" unless proof
      raise Invalid, "Prepare protected history for visibility settings" unless store
      data = row.fetch("data").merge("engine" => row.fetch("engine"), "owner" => proof)
      store.append(row.merge("kind" => MemberVisibility::BINDING, "engine" => @engine, "member" => member, "data" => data))
    end

    def retained(row, members:, issue:)
      raise Invalid, "Visibility history profile mismatch" unless row["engine"] == @engine
      member = row.fetch("member")
      unique!(member)
      data = row.fetch("data")
      unless members.include?(member) && proofs(members)[member] == data["owner"]
        issue.call(KIND, member, "Changed or unavailable account or privacy settings. Earlier choices withheld")
        return
      end
      row.merge("kind" => KIND, "engine" => data.fetch("engine"), "data" => data.except("engine", "owner"))
    end

    private

    def unique!(member)
      raise Invalid, "Duplicate protected visibility record" unless @seen.add?(member)
    end

    def proofs(ids)
      return @proofs if @proofs
      @proofs = {}
      return @proofs unless readable?
      evidence = NativeMemberEvidence.new(@db, @engine, nil, issue: nil)
      ids.each_slice(250) do |page|
        targets = read(page).filter_map { |id, (placeholder, fields)| id if placeholder && fields == @defaults }
        @proofs.merge!(evidence.disabled_account_proofs(targets)) unless targets.empty?
      end
      @proofs
    end

    def readable?
      columns = @db.query(<<~SQL).rows.to_h
        SELECT column_name,data_type FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{@table}'
      SQL
      columns.key?(@email) && [@id, *@defaults.keys].all? { |name| %w[tinyint smallint mediumint int bigint].include?(columns[name]) }
    end

    def read(page)
      ids = page.map { |id| Integer(id) }.join(",")
      # Limit the private account check to possible placeholders. Use the
      # same exact, case-sensitive predicate as the native contact reader.
      rows = @db.query(<<~SQL).rows
        SELECT #{@id}, IF(LEFT(#{@email},3)='rb-',#{@email},NULL), #{@defaults.keys.join(",")}
        FROM {prefix}#{@table} WHERE #{@id} IN (#{ids})
      SQL
      rows.group_by(&:first).to_h do |id, matches|
        _, placeholder, *flags = matches.first
        if matches.one? && flags.all? { |flag| [0, 1].include?(flag) }
          generated = placeholder.is_a?(String) && placeholder.ascii_only? && MemberEvidence::PLACEHOLDER.match?(placeholder)
          [id, [generated, @defaults.keys.zip(flags).to_h]]
        else
          [id, nil]
        end
      end
    end
  end
end
