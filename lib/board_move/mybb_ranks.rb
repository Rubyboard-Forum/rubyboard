require "set"

module BoardMove
  # MyBB separates global post-count titles from a member's explicit text
  # override. Display groups are deliberately outside this cosmetic bridge.
  class MybbRanks
    MAX_ID = 2**63 - 1
    MAX_MEMBER = 2**32 - 1
    MAX_NATIVE_LADDER_ID = 65_535
    MAX_DEFINITIONS = 100_000
    MAX_MINIMUM = 2**31 - 1
    INTEGER_TYPES = %w[tinyint smallint mediumint int bigint].freeze
    TEXT_TYPES = %w[char varchar tinytext text mediumtext longtext].freeze
    LADDER = %w[utid posts title stars starimage].freeze
    USER_IDENTITY = %w[uid usergroup email usertitle].freeze
    ACTIVITY = %w[lastactive lastvisit].freeze

    def initialize(db, engine, issue:, tag: nil)
      raise BoardTransfer::Invalid, "Expected MyBB 1.8" unless engine == "mybb18"
      if tag && (!tag.is_a?(String) || !tag.ascii_only? || !/\A[a-f0-9]{12}\z/.match?(tag))
        raise BoardTransfer::Invalid, "Invalid destination import tag"
      end
      @db, @issue, @tag = db, issue, tag
      @columns, @installed_specials = {}, {}
      @assigned, @reported = Set.new, Set.new
      @written = 0
    end

    def catalog(members:)
      return enum_for(__method__, members: members) unless block_given?
      count = 0
      if ladder_schema?
        duplicates = duplicate_minima
        each_ladder do |id, minimum, label, stars, image|
          count += 1
          check_count!(count)
          unless id?(id) && minimum?(minimum) && label?(label)
            omit(id, "MyBB rank label, identifier or post threshold is invalid")
            next
          end
          if duplicates.include?(minimum)
            omit(id, "MyBB rank has an ambiguous repeated post threshold")
            next
          end
          unless stars?(stars)
            omit(id, "MyBB rank star count is outside the portable range; decoration omitted")
            stars = 0
          end
          unless image?(image)
            omit(id, "MyBB rank image reference is unsafe or unsupported; omitted")
            image = ""
          end
          yield fields(id, label, minimum, stars, image)
        end
      end
      special_index(members).each do |label, id|
        count += 1
        check_count!(count)
        yield fields(id, label, nil, 0, "")
      end
    end

    def assignments(members:)
      return enum_for(__method__, members: members) unless block_given?
      titles = special_index(members)
      return if titles.empty?
      each_custom_title(@selected_members) do |member, label|
        rank = titles[label]
        yield member, rank if rank
      end
    end

    # Post-count thresholds are global and duplicate minima are ambiguous.
    # Existing rows are either exactly reused or left untouched. Source
    # image paths are evidence only, and never written in the new ladder.
    def install(row)
      unless row.is_a?(Hash) && id?(row["id"]) && label?(row["label"]) &&
          (row["minimum"].nil? || minimum?(row["minimum"])) && row.key?("minimum") &&
          stars?(row.fetch("stars", 0)) && image?(row.fetch("image", ""))
        return omit(row["id"], "Invalid MyBB rank definition omitted") if row.is_a?(Hash) && id?(row["id"])
        raise BoardTransfer::Invalid, "Invalid MyBB rank definition"
      end
      check_count!(@written + 1)
      if row["minimum"].nil?
        native = install_special(row)
        @written += 1 if native
        return native
      end
      unless ladder_schema?(write: true)
        return omit(row["id"], "MyBB rank ladder storage unavailable")
      end
      unless fits_text?("usertitles", "title", row["label"]) && row["minimum"] <= integer_limit("usertitles", "posts") &&
          row.fetch("stars", 0) <= integer_limit("usertitles", "stars")
        return omit(row["id"], "MyBB rank exceeds its native storage")
      end
      @db.require_transactional!(%w[usertitles])
      matches = @db.query("SELECT utid,title,stars,starimage FROM {prefix}usertitles WHERE posts=#{row['minimum']} LIMIT 2 FOR UPDATE").rows
      if matches.any?
        if matches.one? && id?(matches.first[0]) && matches.first.drop(1).eql?([row["label"], row.fetch("stars", 0), row.fetch("image", "")])
          @written += 1
          return matches.first[0]
        end
        return omit(row["id"], "MyBB rank post threshold already has a different or ambiguous title")
      end
      native = @db.insert("usertitles", posts: row["minimum"], title: row["label"], stars: row.fetch("stars", 0), starimage: "")
      raise BoardTransfer::Invalid, "Invalid allocated MyBB rank identifier" unless id?(native)
      @written += 1
      omit(row["id"], "MyBB rank image retained as evidence; image path was not installed") unless row.fetch("image", "").empty?
      unless @cache_notice
        @cache_notice = true
        omit(row["id"], "Rebuild MyBB usertitle cache before opening the destination")
      end
      native
    end

    # A custom title can be applied only to the exact fresh disabled account
    # allocated for this package. No permission, group or count is modified.
    def assign(member:, rank:, source_member: member)
      unless member_id?(member) && id?(rank)
        raise BoardTransfer::Invalid, "Invalid MyBB rank assignment"
      end
      label = @installed_specials[rank]
      return omit(source_member, "MyBB member assignments require an explicit custom title") unless label
      unless @tag && user_schema?(write: true) && !@assigned.include?(member)
        return omit(source_member, "Fresh disabled MyBB member could not be verified for custom title")
      end
      @db.require_transactional!(%w[users])
      selected = USER_IDENTITY + (ACTIVITY & columns("users").keys)
      selected << "displaygroup" if numeric?("users", "displaygroup")
      rows = @db.query("SELECT #{selected.join(',')} FROM {prefix}users WHERE uid=#{member} FOR UPDATE").rows
      current = selected.zip(rows.first).to_h if rows.one?
      unless current && current["uid"].eql?(member) && current["usergroup"].eql?(7) && current["usertitle"] == "" &&
          current["email"].is_a?(String) && current["email"].ascii_only? && /\Arb-#{@tag}-[1-9][0-9]{0,18}@example\.invalid\z/.match?(current["email"]) &&
          (ACTIVITY & selected).all? { |name| current[name].eql?(0) } && (!current.key?("displaygroup") || current["displaygroup"].eql?(0))
        return omit(source_member, "Fresh disabled MyBB member could not be verified for custom title")
      end
      @db.update("users", "uid", member, usertitle: label)
      @assigned << member
      true
    end

    private

    def fields(id, label, minimum, stars, image)
      { "id" => id, "label" => label, "minimum" => minimum, "stars" => stars, "image" => image }
    end

    def id?(id) = id.is_a?(Integer) && id.between?(1, MAX_ID)
    def member_id?(id) = id.is_a?(Integer) && id.between?(1, MAX_MEMBER)
    def minimum?(value) = value.is_a?(Integer) && value.between?(0, MAX_MINIMUM)
    def stars?(value) = value.is_a?(Integer) && value.between?(0, 255)

    def text?(value)
      value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) && !value.match?(/\p{C}/)
    end

    def label?(label)
      text?(label) && label.length.between?(1, 255) && label.strip == label && !label.match?(/[<>]/)
    end

    def image?(value)
      return true if value == ""
      return false unless text?(value) && value.length <= 255 && !value.match?(/[\\:%?#<>"']/)
      path = value.delete_prefix("{theme}/")
      return false if path.match?(/[{}]/)
      parts = path.split("/", -1)
      parts.any? && parts.all? { |part| !part.empty? && !part.start_with?(".") && part.strip == part }
    end

    def omit(id, reason)
      @issue.call("rank", id, reason) if id?(id) && @reported.add?([id, reason])
      nil
    end

    def check_count!(count)
      raise BoardTransfer::Invalid, "Too many MyBB rank definitions" if count > MAX_DEFINITIONS
    end

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h do |name, type, full_type, chars, bytes, extra|
        SELECT column_name,data_type,column_type,character_maximum_length,character_octet_length,extra
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
        [name, { type: type, full_type: full_type, chars: chars, bytes: bytes, extra: extra }]
      end
    end

    def numeric?(table, field)
      INTEGER_TYPES.include?(columns(table).dig(field, :type))
    end

    def string?(table, field)
      TEXT_TYPES.include?(columns(table).dig(field, :type))
    end

    def ladder_schema?(write: false)
      return false unless numeric?("usertitles", "utid") && numeric?("usertitles", "posts") && string?("usertitles", "title")
      return true unless write
      numeric?("usertitles", "stars") && string?("usertitles", "starimage") && columns("usertitles").fetch("utid")[:extra].to_s.include?("auto_increment")
    end

    def user_schema?(write: false)
      return false unless numeric?("users", "uid") && string?("users", "usertitle")
      return true unless write
      numeric?("users", "usergroup") && string?("users", "email") &&
        (ACTIVITY + ["displaygroup"]).all? { |field| !columns("users").key?(field) || numeric?("users", field) }
    end

    def fits_text?(table, field, value)
      column = columns(table).fetch(field)
      value.length <= column[:chars].to_i && value.bytesize <= column[:bytes].to_i
    end

    def integer_limit(table, field)
      column = columns(table).fetch(field)
      bits = { "tinyint" => 8, "smallint" => 16, "mediumint" => 24, "int" => 32, "bigint" => 64 }.fetch(column[:type])
      bits -= 1 unless column[:full_type].include?("unsigned")
      (1 << bits) - 1
    end

    def duplicate_minima
      rows = @db.query("SELECT posts FROM {prefix}usertitles GROUP BY posts HAVING COUNT(*)>1 LIMIT #{MAX_DEFINITIONS + 1}").rows
      check_count!(rows.size)
      rows.flatten.to_set
    end

    def each_ladder
      stars = numeric?("usertitles", "stars") ? "stars" : "0"
      image = string?("usertitles", "starimage") ? "CASE WHEN OCTET_LENGTH(starimage)<=1020 THEN starimage END" : "''"
      after = 0
      loop do
        rows = @db.query("SELECT utid,posts,CASE WHEN OCTET_LENGTH(title)<=1020 THEN title END,#{stars},#{image} FROM {prefix}usertitles WHERE utid>#{after} ORDER BY utid LIMIT 250").rows
        break if rows.empty?
        rows.each { |row| yield(*row) }
        after = rows.last.first
        break if rows.size < 250
      end
    end

    def selected_members(members)
      ids = members.to_a
      raise BoardTransfer::Invalid, "Invalid MyBB rank member selection" unless ids.all? { |id| member_id?(id) }
      ids.sort
    end

    def each_custom_title(ids)
      return unless user_schema?
      ids.each_slice(250) do |batch|
        next if batch.empty?
        @db.query("SELECT uid,CASE WHEN OCTET_LENGTH(usertitle)<=1020 THEN usertitle END FROM {prefix}users WHERE uid IN (#{batch.join(',')}) AND usertitle<>'' ORDER BY uid").rows.each do |member, label|
          if label?(label)
            yield member, label
          elsif !label.is_a?(String) || !label.strip.empty?
            omit(member, "MyBB member custom title cannot be represented as plain text")
          end
        end
      end
    end

    def special_index(members)
      ids = selected_members(members)
      return @source_specials if @selected_members == ids
      @selected_members = ids
      native_max = numeric?("usertitles", "utid") ? @db.query("SELECT MAX(utid) FROM {prefix}usertitles").rows.dig(0, 0) : nil
      base = [native_max || 0, MAX_NATIVE_LADDER_ID].max
      titles = {}
      each_custom_title(ids) do |member, label|
        next if titles.key?(label)
        check_count!(titles.size + 1)
        rank = base + titles.size + 1
        raise BoardTransfer::Invalid, "MyBB rank identifier space exhausted" unless id?(rank)
        titles[label] = rank
        omit(rank, "MyBB custom member titles retained as synthetic special ranks") unless @special_notice
        @special_notice = true
      end
      @source_specials = titles
    end

    def install_special(row)
      unless user_schema?(write: true) && fits_text?("users", "usertitle", row["label"])
        return omit(row["id"], "MyBB custom title storage unavailable or too short")
      end
      @db.require_transactional!(%w[users])
      # Reserve synthetic IDs beyond the whole native ladder column range,
      # even when more automatic definitions are installed afterwards.
      base = numeric?("usertitles", "utid") ? integer_limit("usertitles", "utid") : MAX_NATIVE_LADDER_ID
      base = [base, MAX_NATIVE_LADDER_ID].max
      native = base + @installed_specials.size + 1
      return omit(row["id"], "MyBB synthetic special rank identifier space unavailable") unless id?(native)
      @installed_specials[native] = row["label"]
      if row.fetch("stars", 0) != 0 || !row.fetch("image", "").empty?
        omit(row["id"], "MyBB custom titles have no independent star count or image")
      end
      native
    end
  end
end
