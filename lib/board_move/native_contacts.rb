require "set"

module BoardMove
  # A contact is a private, directional address-book entry. Never infer
  # reciprocity, send a request, or turn a contact into a PM permission.
  class NativeContacts
    PAGE = 250
    EXCLUDED = "Invalid, duplicate or unavailable contact omitted"
    CONFLICT = "Conflicting ignore or existing relationship kept unchanged"
    UNAVAILABLE = "Native contact storage unavailable"
    PROTECTED = "Native buddy lists affect privacy or inbox access. Contact list left private"
    UNSAFE = "Cannot safely assign friends to this destination account"
    ZEBRA = %w[user_id zebra_id friend foe].freeze
    INTEGER_TYPES = %w[tinyint smallint mediumint int bigint].freeze
    SELECTOR = /\A[1-9]\d{0,9}\z/n

    def initialize(db, engine)
      @db = db
      case engine
      when "phpbb30", "phpbb31", "phpbb32", "phpbb33"
        @table, @key, @role = %w[users user_id user_type]
      when "mybb18"
        @table, @key, @role, @list, @ignore = %w[users uid usergroup buddylist ignorelist]
      when "smf20", "smf21"
        @table, @key, @role, @list, @ignore = %w[members id_member is_activated buddy_list pm_ignore_list]
      else
        raise BoardTransfer::Invalid, "Unknown contact profile"
      end
    end

    def read(members:, issue:, &block)
      return enum_for(__method__, members: members, issue: issue) unless block
      unless readable?
        members.each { |id| issue.call("contact", id, UNAVAILABLE) if id?(id) }
        return
      end
      included = included_members(members)
      included.each_slice(PAGE) do |owners|
        if @list
          read_lists(owners, included, issue, &block)
        else
          read_zebra(owners, included, issue, &block)
        end
      end
    end

    # A missing key means the owner's current exclusions could not be
    # verified. Never restore a sealed contact into such a list.
    def ignored_pairs(owners:)
      return {} unless readable?
      verified = {}
      included_members(owners).each_slice(PAGE) do |batch|
        if @list
          rows = @db.query(<<~SQL).rows
            SELECT #{@key},IF(OCTET_LENGTH(#{@ignore})<=65535,#{@ignore},NULL),#{@ignore} IS NULL
            FROM {prefix}#{@table} WHERE #{@key} IN (#{batch.join(",")})
          SQL
          rows.each do |member, csv, absent|
            csv = "" if absent == 1 && @ignore == "pm_ignore_list"
            next unless csv.is_a?(String)
            tokens = csv.b.split(",", -1)
            next unless tokens.all? { |token| SELECTOR.match?(token) && id?(token.to_i) && token.to_i != member }
            verified[member] = tokens.map(&:to_i).to_set
          end
        else
          batch.each { |owner| verified[owner] = Set.new }
          zebra_rows(batch) do |owner, peer, _, _, low, high, count, _, foes|
            next if low == 0 && high == 0 && count == foes
            if low == 1 && high == 1 && count == foes && id?(peer) && peer != owner
              verified[owner]&.add(peer)
            else
              verified.delete(owner)
            end
          end
        end
      end
      verified
    end

    # Called after ignore lists have been written. SMF uses buddies to
    # admit senders and filter notifications. MyBB also exposes last-active
    # time in the buddy popup and normally requests the other user's consent.
    # Leave these relationships for the protected history layer instead.
    def write(member:, peers:, issue:)
      raise BoardTransfer::Invalid, "Invalid destination contact owner" unless id?(member)
      raise BoardTransfer::Invalid, "Invalid destination contacts" unless peers.is_a?(Array)
      return if peers.empty?
      warn = ->(reason) { issue.call("contact", member, reason) }
      return warn.call(PROTECTED) if @list
      return warn.call(UNAVAILABLE) unless readable? && columns("users").key?("user_email") &&
        integer_columns?("users", %w[group_id user_allow_viewonline])

      @transactional ||= @db.require_transactional!(%w[users zebra])
      tag = new_accounts([member])[member]
      return warn.call(UNSAFE) unless tag && !message_rules?(member)
      unique = peers.select { |peer| id?(peer) && peer != member }.uniq
      warn.call(EXCLUDED) if unique.size != peers.size
      unique.each_slice(PAGE) do |batch|
        verified = new_accounts(batch)
        safe = batch.select { |peer| verified[peer] == tag }
        warn.call(UNSAFE) if safe.size != batch.size
        next if safe.empty?
        current = @db.query(<<~SQL).rows.flatten
          SELECT zebra_id FROM {prefix}zebra
          WHERE user_id=#{member} AND zebra_id IN (#{safe.join(",")}) FOR UPDATE
        SQL
        warn.call(CONFLICT) if current.any?
        fresh = safe - current
        next if fresh.empty?
        tuples = fresh.map { |peer| "(#{member},#{peer},1,0)" }
        @db.query("INSERT INTO {prefix}zebra (user_id,zebra_id,friend,foe) VALUES #{tuples.join(",")}")
      end
    end

    private

    def id?(id) = id.is_a?(Integer) && id.between?(@key == "user_id" ? 2 : 1, 2**32 - 1)

    def columns(table)
      @columns ||= {}
      @columns[table] ||= @db.query(<<~SQL).rows.to_h
        SELECT column_name,data_type FROM information_schema.columns
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
    end

    def readable?
      return false unless integer_columns?(@table, [@key, @role])
      return ([@list, @ignore] - columns(@table).keys).empty? if @list
      integer_columns?("zebra", ZEBRA)
    end

    def integer_columns?(table, names)
      names.all? { |column| INTEGER_TYPES.include?(columns(table)[column]) }
    end

    # An archived member may be inactive or staff. Keeping a private
    # reference does not restore privileges or authorize a claim.
    def included_members(members)
      included = Set.new
      members.each_slice(PAGE) do |page|
        ids = page.select { |member| id?(member) }
        next if ids.empty?
        sql = "SELECT #{@key},#{@role} FROM {prefix}#{@table} WHERE #{@key} IN (#{ids.join(",")}) ORDER BY #{@key}"
        @db.query(sql).rows.each do |id, role|
          next unless id?(id) && role.is_a?(Integer)
          next if @role == "user_type" && ![0, 1, 3].include?(role)
          next if @role == "usergroup" && role <= 1
          included << id
        end
      end
      included
    end

    # Stock buddy lists use TEXT. Parse only whole decimal tokens. Never
    # execute a selector as SQL, or consult pending MyBB buddyrequests.
    def read_lists(owners, included, issue)
      rows = @db.query(<<~SQL).rows
        SELECT #{@key},IF(OCTET_LENGTH(#{@list})<=65535,#{@list},NULL),
          IF(COALESCE(OCTET_LENGTH(#{@ignore}),0)<=65535,COALESCE(#{@ignore},''),NULL)
        FROM {prefix}#{@table} WHERE #{@key} IN (#{owners.join(",")})
        AND (#{@list} IS NULL OR OCTET_LENGTH(#{@list})>0) ORDER BY #{@key}
      SQL
      rows.each do |member, list, ignore|
        if !list.is_a?(String) || !ignore.is_a?(String)
          issue.call("contact", member, EXCLUDED)
          next
        end
        ignored = ignore.b.split(",").filter_map { |token| token.strip.to_i if SELECTOR.match?(token.strip) }.to_set
        seen = Set.new
        omitted = conflict = false
        list.b.split(",", -1).each do |token|
          peer = SELECTOR.match?(token) ? token.to_i : nil
          if !peer || !included.include?(peer) || member == peer || !seen.add?(peer)
            omitted = true
          elsif ignored.include?(peer)
            conflict = true
          else
            yield member, peer
          end
        end
        issue.call("contact", member, EXCLUDED) if omitted
        issue.call("contact", member, CONFLICT) if conflict
      end
    end

    def read_zebra(owners, included, issue)
      zebra_rows(owners) do |owner, peer, first, last, low, high, count, friends, foes|
        next if first == 0 && last == 0
        if owner == peer || !included.include?(peer) || first != 1 || last != 1 || count != friends || count != foes
          issue.call("contact", owner, EXCLUDED)
        elsif low != 0 || high != 0
          issue.call("contact", owner, CONFLICT)
        else
          issue.call("contact", owner, EXCLUDED) if count > 1
          yield owner, peer
        end
      end
    end

    def zebra_rows(owners)
      cursor = ""
      loop do
        rows = @db.query(<<~SQL).rows
          SELECT user_id,zebra_id,MIN(friend),MAX(friend),MIN(foe),MAX(foe),COUNT(*),COUNT(friend),COUNT(foe)
          FROM {prefix}zebra WHERE user_id IN (#{owners.join(",")}) #{cursor}
          GROUP BY user_id,zebra_id ORDER BY user_id,zebra_id LIMIT #{PAGE}
        SQL
        rows.each { |row| yield(*row) }
        break if rows.size < PAGE
        owner, peer = rows.last
        after = peer.nil? ? "IS NOT NULL" : ">#{Integer(peer)}"
        cursor = "AND (user_id>#{owner} OR (user_id=#{owner} AND zebra_id #{after}))"
      end
    end

    def new_accounts(ids)
      rows = @db.query(<<~SQL).rows
        SELECT user_id,user_email FROM {prefix}users
        WHERE user_id IN (#{ids.join(",")}) AND user_type=1 AND group_id=0 AND user_allow_viewonline=0 FOR UPDATE
      SQL
      rows.to_h.transform_values { |email| email.to_s[/\Arb-([0-9a-f]{12})-[1-9]\d*@example\.invalid\z/, 1] }
    end

    # A new account has no sender rules. Existing friend-based rules
    # could silently reroute or delete incoming PMs.
    def message_rules?(member)
      return false if columns("privmsgs_rules").empty?
      return true unless columns("privmsgs_rules").key?("user_id")
      @db.query("SELECT 1 FROM {prefix}privmsgs_rules WHERE user_id=#{member} LIMIT 1").rows.any?
    end
  end
end
