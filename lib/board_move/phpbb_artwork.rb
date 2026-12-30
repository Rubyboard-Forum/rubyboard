require "cgi"
require "set"
require_relative "artwork_record"

module BoardMove
  # phpBB stores one row per smiley code. Even aliases on the same image
  # can have separate positions, descriptions and posting-page visibility.
  class PhpbbArtwork
    TABLES = { "smiley" => "smilies", "icon" => "icons" }.freeze
    LINKS = { "post" => "posts", "topic" => "topics" }.freeze
    BITS = { "tinyint" => 8, "smallint" => 16, "mediumint" => 24, "int" => 32, "bigint" => 64 }.freeze
    FILE = %r{\A(?:[a-z0-9][a-z0-9_-]*/)*[a-z0-9][a-z0-9_.-]*\.(?:gif|png|jpe?g)\z}i

    def initialize(db, engine, issue:)
      raise BoardTransfer::Invalid, "Expected phpBB artwork profile" unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
      @db, @issue = db, issue
      @columns, @icons, @transactional = {}, {}, Set.new
    end

    def catalog(forums:)
      return enum_for(__method__, forums: forums) unless block_given?
      @icons.clear
      TABLES.each_key do |kind|
        each_definition(kind) do |fields, path|
          @icons[fields["id"]] = path if kind == "icon"
          yield fields, path
        end
      end
      @catalogued = true
    end

    def links(posts:, topics:)
      return enum_for(__method__, posts: posts, topics: topics) unless block_given?
      unless @catalogued
        each_definition("icon") { |fields, path| @icons[fields["id"]] = path }
        @catalogued = true
      end
      LINKS.each do |kind, table|
        next unless link_columns?(kind)
        key = "#{kind}_id"
        (kind == "post" ? posts : topics).each_slice(250) do |ids|
          raise BoardTransfer::Invalid, "Invalid phpBB icon target" unless ids.all? { |id| ArtworkRecord.id?(id) }
          @db.query(<<~SQL).rows.each do |target, icon|
            SELECT #{key},icon_id FROM {prefix}#{table}
            WHERE #{key} IN (#{ids.join(",")}) AND icon_id<>0 ORDER BY #{key}
          SQL
            if @icons.key?(icon)
              yield kind, target, icon
            else
              omit(target, "Unavailable phpBB icon reference omitted")
            end
          end
        end
      end
    end

    def install(fields, forums:, filename:, width:, height:)
      raise BoardTransfer::Invalid, "Expected a phpBB artwork definition and file writer" unless fields.is_a?(Hash) && block_given?
      data = ArtworkRecord.validate!(fields)
      kind, id, label, codes, position = data.values_at("kind", "id", "label", "codes", "position")
      unless filename.is_a?(String) && filename.ascii_only? && /\Arb[0-9a-f]{16}\.png\z/.match?(filename) &&
          [width, height].all? { |n| n.is_a?(Integer) && n.between?(1, 192) }
        raise BoardTransfer::Invalid, "Invalid phpBB artwork file"
      end
      return omit(id, "Forum-specific artwork cannot be made global on phpBB") unless data["forum"].zero?
      if kind == "smiley" && !data["visible"]
        return omit(id, "phpBB has no hidden smileys. The secondary picker is public")
      end
      table = TABLES.fetch(kind)
      return omit(id, "Destination phpBB artwork storage unavailable") unless storage?(kind, write: true)
      transactional!(table, "config")
      return omit(id, "Nonstandard or unavailable phpBB artwork directory") unless stock_path?(table, lock: true)
      stem = kind == "icon" ? "icons" : "smiley"
      label_column = kind == "icon" ? "icons_alt" : "emotion"
      attributes = { "#{stem}_url" => filename, "#{stem}_order" => position, "#{stem}_width" => width,
        "#{stem}_height" => height, "display_on_posting" => data["visible"] && !data["popup"] ? 1 : 0 }
      if columns(table).key?(label_column)
        attributes[label_column] = encode(label)
      elsif !label.empty?
        omit(id, "This phpBB release cannot store icon labels")
      end
      unless safe_label?(label) && codes.all? { |code| safe_code?(code) && fits?(table, "code", encode(code)) } &&
          attributes.all? { |key, value| fits?(table, key, value) }
        return omit(id, "Artwork text, size or position cannot be represented safely in phpBB")
      end
      if occupied?(kind, filename, codes)
        return omit(id, "Existing phpBB artwork filename or smiley code left unchanged")
      end
      omit(id, "phpBB uses a single artwork list without row breaks") unless data["row"].zero?
      path = "images/#{table}/#{filename}"
      yield path
      if kind == "icon"
        native = insert!(table, attributes)
        check_unused!(native)
        @icons[native] = path
        native
      else
        codes.map { |code| insert!(table, attributes.merge("code" => encode(code))) }.first
      end
    end

    # NativeTarget supplies only new destination IDs. A topic and its first
    # post have independent icon_id columns. Never mirror one onto the other.
    def link(kind:, target:, icon:)
      unless LINKS.key?(kind) && ArtworkRecord.id?(target) && ArtworkRecord.id?(icon) && @icons.key?(icon)
        raise BoardTransfer::Invalid, "Invalid phpBB artwork link"
      end
      return omit(target, "Destination phpBB icon field unavailable") unless link_columns?(kind)
      table = LINKS.fetch(kind)
      transactional!(table, "icons", "config")
      unless stock_path?("icons", lock: true) && fits?(table, "icon_id", icon)
        raise BoardTransfer::Invalid, "Unsafe phpBB icon destination"
      end
      rows = @db.query("SELECT icons_url FROM {prefix}icons WHERE icons_id=#{icon} FOR UPDATE").rows
      unless rows.one? && "images/icons/#{rows.first.first}" == @icons.fetch(icon)
        raise BoardTransfer::Invalid, "Destination phpBB icon changed"
      end
      result = @db.query("UPDATE {prefix}#{table} SET icon_id=#{icon} WHERE #{kind}_id=#{target} AND icon_id=0")
      raise BoardTransfer::Invalid, "Missing or occupied phpBB icon target" unless result.affected_rows == 1
      true
    end

    private

    def omit(id, reason)
      @issue.call("artwork", id, reason)
      nil
    end

    def transactional!(*tables)
      unchecked = tables - @transactional.to_a
      return if unchecked.empty?
      @db.require_transactional!(unchecked)
      @transactional.merge(unchecked)
    end

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.to_h do |name, type, spec, length, charset, key, extra|
        SELECT column_name,data_type,column_type,character_maximum_length,character_set_name,column_key,extra
        FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
        bits = BITS[type]
        limit = (1 << (bits - (spec.include?("unsigned") ? 0 : 1))) - 1 if bits
        [name, { limit: limit, chars: (length if type == "varchar"), charset: charset,
          primary: key == "PRI", automatic: extra == "auto_increment" }]
      end
    end

    def fits?(table, name, value)
      column = columns(table).fetch(name)
      return value.between?(0, column[:limit]) if value.is_a?(Integer) && column[:limit]
      value.is_a?(String) && column[:chars] && value.length <= column[:chars] &&
        (value.ascii_only? || column[:charset] == "utf8mb4" ||
          (%w[utf8 utf8mb3].include?(column[:charset]) && !value.match?(/[\u{10000}-\u{10ffff}]/u)))
    end

    def storage?(kind, write: false)
      defs = columns(TABLES.fetch(kind))
      stem = kind == "icon" ? "icons" : "smiley"
      text = kind == "smiley" ? %w[code emotion smiley_url] : %w[icons_url]
      text << "icons_alt" if kind == "icon" && defs.key?("icons_alt")
      numbers = %w[id width height order].map { |field| "#{stem}_#{field}" } << "display_on_posting"
      key = defs["#{stem}_id"]
      key && key[:primary] && (!write || key[:automatic]) &&
        text.all? { |name| defs.dig(name, :chars) } && numbers.all? { |name| defs.dig(name, :limit) }
    end

    def link_columns?(kind)
      fields = columns(LINKS.fetch(kind))
      key = fields["#{kind}_id"]
      key && key[:primary] && key[:limit] && fields.dig("icon_id", :limit)
    end

    def stock_path?(table, lock: false)
      cols = columns("config")
      return false unless cols.key?("config_name") && cols.key?("config_value")
      result = @db.query(<<~SQL)
        SELECT BINARY config_value='images/#{table}',#{cols.key?("is_dynamic") ? "is_dynamic" : "0"}
        FROM {prefix}config WHERE BINARY config_name='#{table}_path' LIMIT 2 #{'FOR UPDATE' if lock}
      SQL
      raise BoardTransfer::Invalid, "phpBB artwork requires an import transaction" if lock && !result.in_transaction?
      result.rows == [[1, 0]]
    end

    def each_definition(kind)
      table = TABLES.fetch(kind)
      return if columns(table).empty?
      unless storage?(kind) && stock_path?(table)
        return omit(0, "Unsupported phpBB artwork table or directory")
      end
      stem = kind == "icon" ? "icons" : "smiley"
      caption = columns(table).key?("icons_alt") ? "icons_alt" : "''"
      extra = kind == "smiley" ? "emotion,code" : "#{caption},NULL"
      records = @db.query(<<~SQL).rows
        SELECT #{stem}_id,#{stem}_url,#{stem}_order,display_on_posting,#{extra}
        FROM {prefix}#{table} ORDER BY #{stem}_id LIMIT #{ArtworkRecord::MAX_ITEMS + 1}
      SQL
      if records.length > ArtworkRecord::MAX_ITEMS
        raise BoardTransfer::Invalid, "Too many native phpBB artwork definitions"
      end
      counts = records.map { |row| decode(row.last) }.tally if kind == "smiley"
      records.each do |id, file, position, visible, raw, code|
        label, token = decode(raw), decode(code)
        unless ArtworkRecord.id?(id) && file.is_a?(String) && file.ascii_only? && file.bytesize <= 255 &&
            FILE.match?(file) && !file.include?("..") && safe_label?(label) &&
            (kind == "icon" || (safe_code?(token) && counts[token] == 1)) &&
            position.is_a?(Integer) && position.between?(0, 2**32 - 1) && [0, 1].include?(visible)
          omit(id, "Invalid or ambiguous phpBB artwork definition omitted")
          next
        end
        fields = { "kind" => kind, "id" => id, "label" => label, "codes" => token ? [token] : [],
          "position" => position, "visible" => visible == 1, "forum" => 0, "row" => 0 }
        # generate_smilies('window') still displays these codes, even
        # though the inline picker filters them out.
        fields.merge!("visible" => true, "popup" => true) if kind == "smiley" && visible.zero?
        yield fields, "images/#{table}/#{file}"
      end
    end

    # Legacy phpBB interpolates smiley codes in both HTML comments and
    # inline JavaScript. Keep the canonical spelling intact in both contexts.
    def safe_code?(value)
      value && value.bytesize.between?(1, 96) && value.length <= 50 &&
        !value.match?(/[[:space:][:cntrl:]<>"'`&\\${}\[\]]|--|\p{C}/u)
    end

    def safe_label?(value)
      value && value.length <= 255 && !value.match?(/[<>{}\\\[\]]|\$\d|\p{C}|\u2028|\u2029/u)
    end

    def decode(raw)
      CGI.unescapeHTML(raw) if raw.is_a?(String) && raw.valid_encoding?
    end

    def encode(text) = CGI.escapeHTML(text).gsub("&#39;", "'")

    def occupied?(kind, filename, codes)
      table = TABLES.fetch(kind)
      field = kind == "icon" ? "icons_url" : "smiley_url"
      terms = ["LOWER(#{field})='#{filename}'"]
      if codes.any?
        # The modern formatter decodes existing numeric references as well.
        # Compare these spellings before inserting the entire alias set.
        @encoded ||= @db.query("SELECT code FROM {prefix}smilies WHERE INSTR(code,'&')>0 LIMIT #{ArtworkRecord::MAX_ITEMS + 1} FOR UPDATE").rows
          .map { |(code)| decode(code) }
        return true if @encoded.size > ArtworkRecord::MAX_ITEMS || codes.intersect?(@encoded)
        values = codes.map { |code| "CONVERT(X'#{encode(code).unpack1('H*')}' USING utf8mb4)" }
        terms << "code IN (#{values.join(',')})"
      end
      @db.query("SELECT 1 FROM {prefix}#{table} WHERE #{terms.join(' OR ')} LIMIT 1 FOR UPDATE").rows.any?
    end

    def insert!(table, attributes)
      id = @db.insert(table, attributes)
      raise BoardTransfer::Invalid, "Invalid installed phpBB artwork identifier" unless ArtworkRecord.id?(id)
      id
    end

    # A reset AUTO_INCREMENT can revive a dangling reference in existing
    # discussions or private mail. Check once per import, before linking.
    def check_unused!(icon)
      @last_reference ||= %w[posts topics privmsgs].filter_map do |table|
        next unless columns(table).dig("icon_id", :limit)
        [table, @db.query("SELECT MAX(icon_id) FROM {prefix}#{table}").rows.dig(0, 0) || 0]
      end.to_h
      @last_reference.each do |table, last|
        next if icon > last
        if @db.query("SELECT 1 FROM {prefix}#{table} WHERE icon_id=#{icon} LIMIT 1").rows.any?
          raise BoardTransfer::Invalid, "New phpBB icon would change an existing message"
        end
      end
    end
  end
end
