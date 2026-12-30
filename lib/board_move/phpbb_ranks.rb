require "cgi"
require "set"

module BoardMove
  # phpBB's _ranks cache sorts the ladder by descending threshold. A
  # nonzero user_rank looks up a special title by ID instead. Neither
  # rank type is a permission group.
  class PhpbbRanks
    LIMIT = 100_000
    NUMBERS = { "tinyint" => 8, "smallint" => 16, "mediumint" => 24, "int" => 32, "bigint" => 64 }.freeze
    IDENTITY = %w[user_id user_type user_inactive_reason user_inactive_time group_id user_lastvisit user_rank].freeze
    FIELDS = "rank_id,rank_title,rank_min,rank_special,rank_image"
    IMAGE = %r{\A(?:\{theme\}/)?(?:[a-z0-9_-][a-z0-9_. -]*/)*[a-z0-9_-][a-z0-9_. -]*\.(?:gif|png|jpe?g|webp|svg)\z}i

    def initialize(db, engine, issue:, tag: nil)
      unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine) &&
          (!tag || (tag.is_a?(String) && tag.ascii_only? && /\A[a-f0-9]{12}\z/.match?(tag)))
        raise BoardTransfer::Invalid, "Invalid phpBB rank profile or import tag"
      end
      @db, @issue, @tag = db, issue, tag
      @columns, @approved = {}, {}
    end

    def catalog(members:)
      return enum_for(__method__, members: members) unless block_given?
      @specials = Set.new
      return if columns("ranks").empty?
      return omit(0, "Unsupported phpBB rank table") unless storage?
      # The stock cache has no secondary sort key. A tie cannot be
      # resolved safely by insertion order or by the smaller ID.
      duplicates = @db.query(<<~SQL).rows.flatten.to_set
        SELECT rank_min FROM {prefix}ranks WHERE rank_special=0
        GROUP BY rank_min HAVING COUNT(*)>1 LIMIT #{LIMIT}
      SQL
      ranks do |id, raw, minimum, special, image|
        title = decode(raw)
        unless id?(id) && plain?(title) && [0, 1].include?(special) && number?(minimum)
          omit(id, "Invalid phpBB title or threshold omitted")
          next
        end
        if special == 1
          @specials << id
          minimum = nil
        elsif duplicates.include?(minimum)
          omit(id, "Ambiguous phpBB rank threshold omitted")
          next
        end
        unless image?(image)
          omit(id, "Unsupported phpBB rank image reference omitted")
          image = ""
        end
        yield({ "id" => id, "label" => title, "minimum" => minimum, "stars" => 0, "image" => image })
      end
    end

    def assignments(members:)
      return enum_for(__method__, members: members) unless block_given?
      catalog(members: members) { |_| } unless @specials
      return if columns("ranks").empty?
      unless %w[user_id user_rank user_type].all? { |key| columns("users").dig(key, :max) }
        return omit(0, "phpBB member titles unavailable")
      end
      members.each_slice(250) do |ids|
        raise BoardTransfer::Invalid, "Invalid phpBB rank member selection" unless ids.all? { |id| id?(id) }
        @db.query(<<~SQL).rows.each do |member, rank|
          SELECT user_id,user_rank FROM {prefix}users WHERE user_id IN (#{ids.join(",")})
          AND user_id>1 AND user_type IN (0,1,3) AND user_rank<>0 ORDER BY user_id
        SQL
          if @specials.include?(rank)
            yield member, rank
          else
            omit(member, "Missing or non-special phpBB member title omitted")
          end
        end
      end
    end

    def install(fields)
      raise BoardTransfer::Invalid, "Invalid phpBB rank" unless fields.is_a?(Hash) && id?(fields["id"])
      id, title, minimum = fields.values_at("id", "label", "minimum")
      stars, image = fields.fetch("stars", 0), fields.fetch("image", "")
      unless fields.key?("minimum") && plain?(title) && (minimum.nil? || number?(minimum)) &&
          stars.is_a?(Integer) && stars.between?(0, 255) && image?(image)
        return omit(id, "Unsupported phpBB rank definition")
      end
      return omit(id, "phpBB rank storage unavailable") unless storage? && columns("ranks").dig("rank_id", :auto)
      encoded = CGI.escapeHTML(title).gsub("&#39;", "'")
      if !fits?(encoded) || (minimum && minimum > columns("ranks").dig("rank_min", :max))
        return omit(id, "Rank title or threshold exceeds phpBB storage")
      end
      if @titles
        require_transaction!(@db.query("SELECT 1"))
      else
        load_destination
      end
      key = title.downcase(:fold)
      if @titles.key?(key)
        row = @titles[key]
        unless row && id?(row.first) && row[1] == encoded && row[3] == (minimum.nil? ? 1 : 0) &&
            (minimum.nil? || (row[2] == minimum && @thresholds[minimum] == row.first)) &&
            (row.last == "" || row.last == image)
          return omit(id, "Existing phpBB title left unchanged")
        end
      elsif !minimum.nil? && @thresholds.key?(minimum)
        return omit(id, "Existing phpBB rank threshold left unchanged")
      else
        raise BoardTransfer::Invalid, "Too many destination phpBB ranks" if @count >= LIMIT
        special = minimum.nil? ? 1 : 0
        native = @db.insert("ranks", rank_title: encoded, rank_min: minimum || 0, rank_special: special, rank_image: "")
        raise BoardTransfer::Invalid, "Invalid installed phpBB rank" unless id?(native)
        guard_references!(native) if special == 1
        row = [native, encoded, minimum || 0, special, ""]
        @titles[key] = row
        @thresholds[minimum] = native if minimum
        @count += 1
        unless @cache_notice
          omit(id, "Purge the phpBB rank cache before reopening the board")
          @cache_notice = true
        end
      end
      omit(id, "Rank stars or image kept only in the transfer") if stars.positive? || row.last != image
      @approved[row.first] = row if minimum.nil?
      row.first
    end

    def assign(member:, rank:, source_member: member)
      unless id?(member) && member > 1 && id?(rank)
        raise BoardTransfer::Invalid, "Invalid phpBB title assignment"
      end
      users = columns("users")
      unless @tag && @approved.key?(rank) && users.dig("user_id", :primary) && users.dig("user_email", :chars) &&
          IDENTITY.all? { |key| users.dig(key, :max) } && rank <= users.dig("user_rank", :max)
        return omit(source_member, "Unverified phpBB title or member. Assignment skipped")
      end
      @user_lock ||= @db.require_transactional!(%w[users ranks])
      current = @db.query("SELECT #{FIELDS} FROM {prefix}ranks WHERE rank_id=#{rank} AND rank_special=1 FOR UPDATE")
      require_transaction!(current)
      return omit(source_member, "Special phpBB title changed. Assignment skipped") unless current.rows == [@approved.fetch(rank)]
      result = @db.query(<<~SQL)
        SELECT user_email FROM {prefix}users WHERE user_id=#{member} AND user_type=1 AND user_rank=0
        AND group_id=0 AND user_inactive_reason=3 AND user_inactive_time>0 AND user_lastvisit=0 FOR UPDATE
      SQL
      email = result.rows.dig(0, 0)
      unless result.rows.one? && email.is_a?(String) && email.ascii_only? && /\Arb-#{@tag}-[1-9][0-9]{0,18}@example\.invalid\z/.match?(email)
        return omit(source_member, "Fresh disabled phpBB account not found. Assignment skipped")
      end
      changed = @db.update("users", "user_id", member, user_rank: rank)
      raise BoardTransfer::Invalid, "Incomplete phpBB title assignment" unless changed.affected_rows == 1
      true
    end

    private

    def omit(id, reason)
      @issue.call("rank", id, reason)
      nil
    end

    def id?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    def number?(value) = value.is_a?(Integer) && value.between?(0, 2**31 - 1)

    def decode(text)
      CGI.unescapeHTML(text) if text.is_a?(String) && text.valid_encoding?
    end

    def plain?(text)
      text.is_a?(String) && text.valid_encoding? && text.length.between?(1, 255) && text == text.strip &&
        !text.match?(/\A[[:space:]]*\z|[<>{}\p{C}\u2028\u2029]|\[\/?[a-zA-Z][^\]]*\]/u)
    end

    def image?(value)
      value.is_a?(String) && (value.empty? ||
        (value.ascii_only? && value.bytesize <= 255 && !value.include?("..") && IMAGE.match?(value)))
    end

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h do |name, type, spec, length, charset, key, extra|
        SELECT column_name,data_type,column_type,character_maximum_length,character_set_name,column_key,extra
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
        bits = NUMBERS[type]
        limit = (1 << (bits - (spec.include?("unsigned") ? 0 : 1))) - 1 if bits
        [name, { max: limit, chars: (length if type == "varchar"), charset: charset,
          primary: key == "PRI", auto: extra == "auto_increment" }]
      end
    end

    def storage?
      cols = columns("ranks")
      cols.dig("rank_id", :primary) && %w[rank_id rank_min rank_special].all? { |key| cols.dig(key, :max) } &&
        %w[rank_title rank_image].all? { |key| cols.dig(key, :chars) }
    end

    def fits?(title)
      col = columns("ranks").fetch("rank_title")
      title.length <= col[:chars] && (title.ascii_only? || col[:charset] == "utf8mb4" ||
        (%w[utf8 utf8mb3].include?(col[:charset]) && !title.match?(/[\u{10000}-\u{10ffff}]/u)))
    end

    def require_transaction!(result)
      raise BoardTransfer::Invalid, "phpBB ranks require the import transaction" unless result.in_transaction?
    end

    def ranks(lock: false)
      cursor = nil
      total = 0
      loop do
        result = @db.query(<<~SQL)
          SELECT #{FIELDS} FROM {prefix}ranks #{"WHERE rank_id>#{cursor}" if cursor}
          ORDER BY rank_id LIMIT 500 #{"FOR UPDATE" if lock}
        SQL
        require_transaction!(result) if lock
        total += result.rows.size
        raise BoardTransfer::Invalid, "Too many phpBB ranks" if total > LIMIT
        result.rows.each { |row| yield row }
        break if result.rows.size < 500
        cursor = result.rows.last.first
      end
      total
    end

    def load_destination
      @db.require_transactional!(%w[ranks])
      @titles, @thresholds = {}, {}
      @count = ranks(lock: true) do |row|
        id, raw, minimum, special = row
        title = decode(raw)
        if title
          key = title.downcase(:fold)
          @titles[key] = @titles.key?(key) ? nil : row
        end
        if special == 0
          @thresholds[minimum] = @thresholds.key?(minimum) ? nil : id
        end
      end
    end

    # A reset AUTO_INCREMENT must not reattach dangling member or group
    # references to a new special title.
    def guard_references!(rank)
      @maxima ||= { "users" => "user_rank", "groups" => "group_rank" }.filter_map do |table, field|
        next unless columns(table).dig(field, :max)
        [table, field, @db.query("SELECT MAX(#{field}) FROM {prefix}#{table}").rows.dig(0, 0) || 0]
      end
      @maxima.each do |table, field, last|
        next if rank > last
        if @db.query("SELECT 1 FROM {prefix}#{table} WHERE #{field}=#{rank} LIMIT 1").rows.any?
          raise BoardTransfer::Invalid, "New phpBB title would change an existing member or group"
        end
      end
    end
  end
end
