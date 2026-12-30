module BoardMove
  # MyBB has one global smiley list and one global post-icon chooser. Native
  # caches are maintained by MyBB itself after the offline import.
  class MybbArtwork
    DIRECTORY = { "smiley" => "images/smilies", "icon" => "images/icons" }.freeze
    TABLES = { "smiley" => "smilies", "icon" => "icons" }.freeze
    KEYS = { "smiley" => "sid", "icon" => "iid" }.freeze
    FIELDS = { "smilies" => %w[sid name find image disporder showclickable], "icons" => %w[iid name path],
      "posts" => %w[pid icon], "threads" => %w[tid icon] }.freeze
    INTEGER_FIELDS = %w[sid iid pid tid disporder showclickable icon].freeze
    INTEGER_TYPES = %w[tinyint smallint mediumint int bigint].freeze
    TEXT_TYPES = %w[char varchar tinytext text mediumtext longtext].freeze
    MAX_ART_ID = 65_535
    MAX_TARGET_ID = 2**32 - 1
    MAX_ALIASES = 32
    MAX_ALIAS_BYTES = 96
    MAX_FIND = MAX_ALIASES * (MAX_ALIAS_BYTES + 1) - 1
    # MyBB replaces substrings before its MyCode parser runs. Accept the
    # conventional emoticon syntax for new aliases, avoiding arbitrary text
    # or pieces of HTML / MyCode that could change existing native messages.
    SAFE_CODE = /\A(?::[A-Za-z0-9][A-Za-z0-9_-]*:|[;:=8xXB][-^']?[()DPpOo\/\\@sS|*]|<3)\z/
    LINK_TABLES = { "post" => ["posts", "pid"], "topic" => ["threads", "tid"] }.freeze

    def initialize(db, engine, issue:)
      raise BoardTransfer::Invalid, "Expected MyBB 1.8" unless engine == "mybb18"
      @db, @issue = db, issue
      @columns, @cache_notices = {}, {}
    end

    def catalog(forums:)
      return enum_for(__method__, forums: forums) unless block_given?
      TABLES.each do |kind, table|
        next unless schema?(table)
        id_column = KEYS.fetch(kind)
        path_column = kind == "smiley" ? "image" : "path"
        fields = [id_column, bounded("name", 1020), bounded(path_column, 880)]
        fields.concat([bounded("find", MAX_FIND), "disporder", "showclickable"]) if kind == "smiley"
        each_definition(table, id_column, fields.join(",")) do |id, label, path, aliases, position, visible|
          unless art_id?(id) && plain_label?(label) && source_path?(kind, path)
            omit(id, "MyBB artwork has an invalid label, identifier or local image path")
            next
          end
          if kind == "smiley"
            codes = aliases.split("\n", -1) if aliases.is_a?(String) && aliases.valid_encoding?
            unless aliases?(codes, kind) && position.is_a?(Integer) && position.between?(0, MAX_ART_ID) && [0, 1].include?(visible)
              omit(id, "MyBB smiley aliases or display settings cannot be preserved")
              next
            end
          else
            codes, position, visible = [], 0, 1
          end
          yield({ "kind" => kind, "id" => id, "label" => label, "codes" => codes, "position" => position,
            "visible" => visible == 1, "forum" => 0, "row" => 0 }, path)
        end
      end
    end

    def links(posts:, topics:)
      return enum_for(__method__, posts: posts, topics: topics) unless block_given?
      { "post" => posts, "topic" => topics }.each do |kind, ids|
        table, id_column = LINK_TABLES.fetch(kind)
        next unless schema?(table)
        ids.each_slice(250) do |batch|
          unless batch.all? { |id| target_id?(id) }
            raise BoardTransfer::Invalid, "Invalid MyBB artwork target selection"
          end
          next if batch.empty?
          @db.query("SELECT #{id_column},icon FROM {prefix}#{table} WHERE #{id_column} IN (#{batch.join(',')}) AND icon>0 ORDER BY #{id_column}").rows.each do |target, icon|
            if art_id?(icon)
              yield kind, target, icon
            else
              omit(target, "MyBB post icon reference is invalid")
            end
          end
        end
      end
    end

    # NativeTarget owns the SQL transaction and the file write / rollback.
    # Art is only added after collision and storage checks on locked rows.
    def install(fields, forums:, filename:, width:, height:)
      validate_install!(fields, filename, width, height)
      kind, id = fields.values_at("kind", "id")
      table = TABLES.fetch(kind)
      if fields["forum"] != 0 || (kind == "icon" && !fields["visible"])
        return omit(id, "MyBB cannot preserve the artwork's forum scope or icon visibility")
      end
      if kind == "smiley" && !fields["codes"].all? { |code| SAFE_CODE.match?(code) }
        return omit(id, "MyBB cannot safely install these smiley aliases")
      end
      unless schema?(table, write: true)
        return omit(id, "MyBB artwork definition storage unavailable")
      end
      path_column = kind == "smiley" ? "image" : "path"
      path = "#{DIRECTORY.fetch(kind)}/#{filename}"
      label = fields.fetch("label")
      unless fits_text?(table, "name", label) && label.length <= 120 && fits_text?(table, path_column, path)
        return omit(id, "MyBB artwork label or local path exceeds its native storage")
      end
      @db.require_transactional!([table])
      if path_collision?(table, path_column, path)
        return omit(id, "A MyBB artwork definition already references this image path")
      end
      values = { "name" => label, path_column => path }
      if kind == "smiley"
        aliases = fields.fetch("codes")
        find = aliases.join("\n")
        return omit(id, "MyBB smiley aliases exceed native storage") unless fits_text?(table, "find", find)
        return omit(id, "A MyBB smiley alias is already in use") if alias_collision?(aliases)
        order = smiley_order(fields.fetch("position"), id)
        return unless order
        values.merge!("find" => find, "disporder" => order, "showclickable" => fields["visible"] ? 1 : 0)
        omit(id, "MyBB has no separate smiley picker row") if fields.fetch("row", 0) != 0
      else
        if equal_value?("icons", "name", label)
          return omit(id, "A MyBB icon label is already in use")
        end
        omit(id, "MyBB has no separate icon position or picker row") if fields["position"] != 0 || fields.fetch("row", 0) != 0
      end
      unless block_given?
        raise BoardTransfer::Invalid, "A safe MyBB artwork file writer is required"
      end
      yield path
      native = @db.insert(table, values)
      raise BoardTransfer::Invalid, "Invalid allocated MyBB artwork identifier" unless art_id?(native)
      ensure_unreferenced!(native) if kind == "icon"
      cache_notice(kind, id)
      native
    end

    # Newly inserted posts and threads start with icon=0. Only the exact
    # requested record is updated, since the first post and thread may have
    # different historical icons in the source database.
    def link(kind:, target:, icon:)
      unless LINK_TABLES.key?(kind) && target_id?(target) && art_id?(icon)
        raise BoardTransfer::Invalid, "Invalid MyBB post icon link"
      end
      table, id_column = LINK_TABLES.fetch(kind)
      unless schema?(table) && schema?("icons")
        return omit(target, "MyBB post icon link storage unavailable")
      end
      @db.require_transactional!([table, "icons"])
      label, path = @db.query("SELECT name,path FROM {prefix}icons WHERE iid=#{icon} FOR UPDATE").rows.first
      row = @db.query("SELECT icon FROM {prefix}#{table} WHERE #{id_column}=#{target} FOR UPDATE").rows
      unless plain_label?(label) && source_path?("icon", path) && row == [[0]] && icon <= integer_limit(table, "icon")
        raise BoardTransfer::Invalid, "MyBB post icon target or definition is unavailable or has changed"
      end
      @db.update(table, id_column, target, icon: icon)
      cache_notice("icon", target)
      true
    end

    private

    # A missing icon ID can still be present on an unrelated old post.
    # Abort the transaction if the allocator filled such a gap.
    def ensure_unreferenced!(icon)
      %w[posts threads privatemessages].each do |table|
        next unless @db.table_names.include?(table)
        next unless @db.query("SHOW COLUMNS FROM {prefix}#{table} LIKE 'icon'").rows.any?
        if @db.query("SELECT 1 FROM {prefix}#{table} WHERE icon=#{icon} LIMIT 1").rows.any?
          raise BoardTransfer::Invalid, "An older MyBB entry already references the allocated icon"
        end
      end
    end

    def validate_install!(fields, filename, width, height)
      unless fields.is_a?(Hash) && TABLES.key?(fields["kind"]) && source_id?(fields["id"]) && plain_label?(fields["label"]) &&
          aliases?(fields["codes"], fields["kind"]) && [true, false].include?(fields["visible"]) &&
          %w[position forum].all? { |key| fields[key].is_a?(Integer) && fields[key].between?(0, 2**63 - 1) } &&
          fields.fetch("row", 0).is_a?(Integer) && fields.fetch("row", 0).between?(0, 2**63 - 1) &&
          filename.is_a?(String) && filename.ascii_only? && /\Arb[0-9a-f]{16}\.png\z/.match?(filename) &&
          [width, height].all? { |value| value.is_a?(Integer) && value.between?(1, 192) }
        raise BoardTransfer::Invalid, "Invalid MyBB artwork installation fields"
      end
    end

    def source_id?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    def art_id?(id) = id.is_a?(Integer) && id.between?(1, MAX_ART_ID)
    def target_id?(id) = id.is_a?(Integer) && id.between?(1, MAX_TARGET_ID)

    def text?(value)
      value.is_a?(String) && (value.encoding == Encoding::UTF_8 || value.ascii_only?) && value.valid_encoding? &&
        !value.empty? && !value.match?(/\p{C}/) && value.strip == value
    end

    def plain_label?(label)
      text?(label) && label.length <= 255 && !label.match?(/[<>]/)
    end

    def aliases?(codes, kind)
      return false unless codes.is_a?(Array)
      return codes.empty? if kind == "icon"
      codes.size.between?(1, MAX_ALIASES) && codes.uniq.size == codes.size &&
        codes.all? { |code| text?(code) && code.bytesize <= MAX_ALIAS_BYTES }
    end

    def source_path?(kind, path)
      return false unless text?(path) && path.length <= 220 && !path.match?(/[\\:%?#<>"']/)
      prefix = DIRECTORY.fetch(kind) + "/"
      return false unless path.start_with?(prefix)
      components = path.delete_prefix(prefix).split("/", -1)
      components.any? && components.all? { |part| !part.empty? && !part.start_with?(".") && part.strip == part }
    end

    def bounded(column, max) = "CASE WHEN OCTET_LENGTH(`#{column}`)<=#{max} THEN `#{column}` END"

    def each_definition(table, key, fields)
      after = 0
      loop do
        rows = @db.query("SELECT #{fields} FROM {prefix}#{table} WHERE #{key}>#{after} ORDER BY #{key} LIMIT 250").rows
        break if rows.empty?
        rows.each { |row| yield(*row) }
        after = rows.last.first
        break if rows.size < 250
      end
    end

    def omit(id, reason)
      @issue.call("artwork", id, reason) if source_id?(id)
      nil
    end

    def cache_notice(kind, id)
      return if @cache_notices[kind]
      @cache_notices[kind] = true
      omit(id, "Rebuild MyBB smiley and post icon caches before opening the destination")
    end

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h do |name, type, full_type, chars, bytes, extra|
        SELECT column_name,data_type,column_type,character_maximum_length,character_octet_length,extra
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
        [name, { type: type, full_type: full_type, chars: chars, bytes: bytes, extra: extra }]
      end
    end

    def schema?(table, write: false)
      fields = FIELDS.fetch(table)
      return false unless fields.all? do |field|
        column = columns(table)[field]
        column && (INTEGER_FIELDS.include?(field) ? INTEGER_TYPES : TEXT_TYPES).include?(column[:type])
      end
      return true unless write
      columns(table).fetch(fields.first)[:extra].to_s.include?("auto_increment")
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

    def equal_value?(table, column, value)
      @db.query("SELECT 1 FROM {prefix}#{table} WHERE CAST(`#{column}` AS BINARY)=X'#{value.b.unpack1('H*')}' LIMIT 1 FOR UPDATE").rows.any?
    end

    def path_collision?(table, path_column, path) = equal_value?(table, path_column, path)

    def alias_collision?(codes)
      conditions = codes.map do |code|
        needle = "\n#{code}\n".b.unpack1("H*")
        "LOCATE(X'#{needle}',CONCAT(CHAR(10),CAST(`find` AS BINARY),CHAR(10)))>0"
      end
      @db.query("SELECT sid FROM {prefix}smilies WHERE #{conditions.join(' OR ')} LIMIT 1 FOR UPDATE").rows.any?
    end

    def smiley_order(requested, id)
      limit = [integer_limit("smilies", "disporder"), MAX_ART_ID].min
      if requested <= limit && @db.query("SELECT sid FROM {prefix}smilies WHERE disporder=#{requested} LIMIT 1 FOR UPDATE").rows.empty?
        return requested
      end
      maximum = @db.query("SELECT disporder FROM {prefix}smilies ORDER BY disporder DESC LIMIT 1 FOR UPDATE").rows.dig(0, 0) || -1
      return omit(id, "MyBB smiley display positions are exhausted") unless maximum < limit
      omit(id, "MyBB smiley display position unavailable; appended to existing definitions")
      maximum + 1
    end
  end
end
