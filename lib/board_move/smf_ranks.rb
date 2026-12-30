require "cgi"
require "digest"
require "set"

module BoardMove
  # SMF's post-count membergroups carry permissions and must never be
  # created, reconfigured or assigned as part of decorative rank migration.
  # The only independent, explicitly assigned title is members.usertitle.
  class SmfRanks
    BATCH = 250
    MAX_ID = 2**63 - 1
    MAX_DEFINITIONS = 100_000
    GROUP_COLUMNS = %w[id_group group_name min_posts].freeze
    MEMBER_IDENTITY = %w[id_member is_activated email_address usertitle].freeze
    IMAGE_PART = /\A[A-Za-z0-9_][A-Za-z0-9_.-]*\z/
    IMAGE_SUFFIX = /\.(?:png|gif|jpe?g|bmp|webp|ico)\z/i

    def initialize(db, engine, issue:, tag: nil)
      raise Invalid, "Unknown SMF rank profile" unless %w[smf20 smf21].include?(engine)
      unless tag.nil? || (tag.is_a?(String) && tag.ascii_only? && /\A[a-f0-9]{12}\z/.match?(tag))
        raise Invalid, "Invalid SMF destination import tag"
      end
      @db, @engine, @issue, @tag = db, engine, issue, tag
      @columns = {}
      @titles = {}
      @assigned = Set.new
    end

    def catalog(members:)
      return enum_for(__method__, members: members) unless block_given?
      automatic = automatic_rows
      duplicate_groups = automatic.map(&:first).tally
      automatic.each do |row|
        if duplicate_groups[row.first] != 1
          warn(row.first, "Ambiguous SMF post-count rank identity omitted")
          next
        end
        definition, complete = automatic_definition(row)
        unless definition
          warn(row.first, "Malformed SMF post-count rank omitted")
          next
        end
        warn(definition["id"], "Some SMF group decoration is unavailable or malformed") unless complete
        yield definition
      end
      observed = {}
      each_title(members) do |member, label|
        id = title_id(label)
        if observed.key?(id)
          raise Invalid, "Ambiguous SMF personal title identity" unless observed[id] == label
        else
          observed[id] = label
          if automatic.size + observed.size > MAX_DEFINITIONS
            raise Invalid, "Too many SMF rank definitions"
          end
        end
      end
      warn(0, "SMF personal titles are disabled in the source display settings") if observed.any? && titles_enabled? == false
      observed.sort.each do |id, label|
        yield rank_fields(id, label, nil, 0, "")
      end
    end

    def assignments(members:)
      return enum_for(__method__, members: members) unless block_given?
      each_title(members) { |member, label| yield member, title_id(label) }
    end

    def install(row)
      unless row.is_a?(Hash) && %w[id label minimum stars image].all? { |key| row.key?(key) } && positive?(row["id"]) && label?(row["label"]) &&
          (row["minimum"].nil? || number?(row["minimum"], 2**31 - 1)) && number?(row["stars"], 255) && portable_image?(row["image"])
        warn(row.is_a?(Hash) ? row["id"] : nil, "Invalid or unsafe SMF rank definition omitted")
        return
      end
      if row["minimum"].nil?
        install_title(row)
      else
        reuse_automatic(row)
      end
    end

    def assign(member:, rank:, source_member: member)
      unless positive?(member) && positive?(rank) && (label = @titles[rank]) && rank > group_ceiling
        warn(source_member, "SMF automatic or unavailable rank cannot be personally assigned")
        return false
      end
      unless @tag && !@assigned.include?(member) && needed_columns?("members", MEMBER_IDENTITY)
        warn(source_member, "Fresh disabled SMF member rank storage unavailable")
        return false
      end
      stored = title_storage(label)
      unless stored
        warn(source_member, "SMF personal title cannot fit the native profile")
        return false
      end
      @db.require_transactional!(%w[members])
      if columns("membergroups").key?("id_group") && @db.query("SELECT id_group FROM {prefix}membergroups WHERE id_group=#{rank} LIMIT 1").rows.any?
        warn(source_member, "SMF personal title identity overlaps a native group")
        return false
      end
      fields = %w[is_activated email_address usertitle] + (columns("members").key?("last_login") ? ["last_login"] : [])
      rows = @db.query("SELECT #{fields.join(',')} FROM {prefix}members WHERE id_member=#{member} FOR UPDATE").rows
      unless fresh?(rows, fields.size == 4)
        warn(source_member, "SMF member not fresh and disabled or already has a personal title")
        return false
      end
      @db.update("members", "id_member", member, usertitle: stored)
      @assigned.add(member)
      true
    end

    private

    def legacy? = @engine == "smf20"
    def decoration_column = legacy? ? "stars" : "icons"
    def positive?(id) = id.is_a?(Integer) && id.between?(1, MAX_ID)
    def number?(value, max) = value.is_a?(Integer) && value.between?(0, max)
    def warn(id, reason) = @issue.call("rank", positive?(id) ? id : 0, reason)

    def label?(value)
      value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
        value.length.between?(1, 255) && !value.strip.empty? && !value.match?(/[<>[:cntrl:]\u2028\u2029]/)
    end

    # SMF stores HTML-escaped values and writes them directly into templates.
    # Decode one layer into a plain label; native writes escape it again.
    def plain_label(raw)
      return unless raw.is_a?(String) && raw.valid_encoding? && raw.bytesize <= 4096
      label = CGI.unescapeHTML(raw)
      label if label?(label)
    rescue ArgumentError, RangeError
      nil
    end

    def portable_image?(value)
      value.is_a?(String) && value.bytesize <= 255 && value != "{theme}/" && safe_image?(value.delete_prefix("{theme}/"))
    end

    def safe_image?(value)
      return true if value == ""
      value.is_a?(String) && value.ascii_only? && value.bytesize.between?(1, 255) && IMAGE_SUFFIX.match?(value) &&
        value.split("/", -1).all? { |part| IMAGE_PART.match?(part) && !part.include?("..") }
    end

    def rank_fields(id, label, minimum, stars, image)
      { "id" => id, "label" => label, "minimum" => minimum, "stars" => stars, "image" => image }
    end

    def columns(table)
      @columns[table] ||= if @db.table_names.include?(table)
        @db.query("SHOW FULL COLUMNS FROM {prefix}#{table}").rows.filter_map do |name, type, collation, *_|
          text = %w[group_name stars icons usertitle email_address variable value].include?(name)
          expected = text ? /\A(?:char|varchar|text|tinytext|mediumtext|longtext)(?:\(|\b)/ : /\A(?:tinyint|smallint|mediumint|int|bigint)(?:\(|\b)/
          [name, [type, collation]] if expected.match?(type)
        end.to_h
      else
        {}
      end
    end

    def needed_columns?(table, names) = (names - columns(table).keys).empty?

    def group_ceiling
      @group_ceiling ||= begin
        maximum = if columns("membergroups").key?("id_group")
          @db.query("SELECT MAX(id_group) FROM {prefix}membergroups").rows.dig(0, 0)
        end
        unless maximum.nil? || number?(maximum, MAX_ID - 1)
          raise Invalid, "SMF group IDs leave no safe personal title identity"
        end
        [65_535, maximum.to_i].max
      end
    end

    def title_id(label)
      limit = MAX_ID - group_ceiling
      raise Invalid, "SMF personal title identity space exhausted" unless limit.positive?
      id = group_ceiling + 1 + (Digest::SHA256.digest(label).unpack1("Q>") % limit)
      if @titles.key?(id) && @titles[id] != label
        raise Invalid, "Ambiguous SMF personal title identity"
      end
      if !@titles.key?(id) && @titles.size >= MAX_DEFINITIONS
        raise Invalid, "Too many SMF personal titles"
      end
      @titles[id] = label
      id
    end

    def automatic_rows(minimum = nil)
      unless needed_columns?("membergroups", GROUP_COLUMNS)
        warn(0, "SMF post-count rank definitions unavailable")
        return []
      end
      decoration = columns("membergroups").key?(decoration_column) ? decoration_column : "NULL"
      condition = minimum.nil? ? "min_posts>=0" : "min_posts=#{minimum}"
      rows = @db.query("SELECT id_group,group_name,min_posts,#{decoration} FROM {prefix}membergroups WHERE #{condition} ORDER BY id_group LIMIT #{MAX_DEFINITIONS + 1}").rows
      raise Invalid, "Too many SMF post-count rank definitions" if rows.size > MAX_DEFINITIONS
      rows
    end

    def automatic_definition(row)
      id, raw, minimum, decoration = row
      label = plain_label(raw)
      return unless positive?(id) && label && number?(minimum, 2**31 - 1)
      stars, image, complete = decode_decoration(decoration)
      [rank_fields(id, label, minimum, stars, image), complete]
    end

    def decode_decoration(raw)
      return [0, "", true] if raw == ""
      return [0, "", false] unless raw.is_a?(String) && raw.valid_encoding?
      match = /\A([0-9]{1,3})#([^#]*)\z/.match(raw)
      return [0, "", false] unless match && number?(Integer(match[1], 10), 255)
      count, image = Integer(match[1], 10), match[2]
      safe = safe_image?(image) && (count.zero? || !image.empty?)
      [count, safe ? image : "", safe]
    end

    def each_title(members)
      unless needed_columns?("members", %w[id_member usertitle])
        warn(0, "SMF explicit member titles unavailable")
        return
      end
      members.each_slice(BATCH) do |ids|
        raise Invalid, "Invalid SMF rank member selection" unless ids.all? { |id| positive?(id) }
        next if ids.empty?
        rows = @db.query(<<~SQL).rows
          SELECT id_member,CASE WHEN OCTET_LENGTH(usertitle)<=4096 THEN usertitle END
          FROM {prefix}members WHERE id_member IN (#{ids.join(',')}) AND usertitle<>'' ORDER BY id_member
        SQL
        rows.group_by(&:first).each do |member, matches|
          label = matches.one? ? plain_label(matches.first[1]) : nil
          unless label
            warn(member, "Malformed or ambiguous SMF personal title omitted")
            next
          end
          yield member, label
        end
      end
    end

    def reuse_automatic(row)
      # An equal threshold with another group makes reuse ambiguous even if
      # one row has matching decorative metadata. Never alter either group.
      matches = automatic_rows(row.fetch("minimum"))
      if matches.one?
        definition, complete = automatic_definition(matches.first)
        return definition["id"] if complete && definition.except("id") == row.slice("label", "minimum", "stars", "image")
      end
      warn(row["id"], "SMF post-count ranks grant permissions; only an existing exact rank can be reused")
      nil
    end

    def install_title(row)
      label = row.fetch("label")
      unless needed_columns?("members", %w[id_member usertitle]) && title_storage(label)
        warn(row["id"], "SMF cannot represent this personal title safely")
        return
      end
      if row["stars"] != 0 || !row["image"].empty?
        warn(row["id"], "SMF personal titles cannot carry independent stars or a rank image")
      end
      if titles_enabled? != true
        warn(row["id"], "SMF personal title display unavailable or disabled; review native settings")
      end
      title_id(label)
    end

    def titles_enabled?
      return unless needed_columns?("settings", %w[variable value])
      rows = @db.query("SELECT value FROM {prefix}settings WHERE variable='titlesEnable'").rows
      return unless rows.one?
      rows == [["1"]]
    end

    def title_storage(label)
      return unless label?(label) && (legacy? || label.length <= 50)
      type, collation = columns("members")["usertitle"]
      return unless type && collation
      stored = CGI.escapeHTML(label)
      length = type[/\((\d+)\)/, 1]
      return if stored.length > (length ? Integer(length) : 255)
      representable = if collation.start_with?("utf8mb4_")
        true
      elsif collation.start_with?("utf8_", "utf8mb3_")
        stored.codepoints.all? { |point| point <= 0xffff }
      elsif collation.start_with?("latin1_")
        stored.encode("Windows-1252").encode("UTF-8") == stored
      else
        stored.ascii_only?
      end
      stored if representable
    rescue EncodingError, ArgumentError
      nil
    end

    def fresh?(rows, has_login)
      return false unless rows.one?
      activated, email, title, login = rows.first
      return false unless activated == 10 && title == "" && (!has_login || login == 0) && email.is_a?(String) && email.ascii_only?
      match = /\Arb-#{@tag}-([1-9][0-9]{0,18})@example\.invalid\z/.match(email)
      match && positive?(Integer(match[1]))
    end
  end
end
