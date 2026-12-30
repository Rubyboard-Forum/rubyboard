require "cgi"
require "pathname"
require "set"

module BoardMove
  # SMF file names, not icon IDs, appear in messages.icon. A topic's icon
  # is the icon of its first message. Smileys are global and their images
  # are selected by each reader's configured smiley pack.
  class SmfArtwork
    BATCH = 250
    SET_NAME = /\A[A-Za-z0-9][A-Za-z0-9_-]{0,47}\z/
    BASENAME = /\A[A-Za-z0-9_][A-Za-z0-9_.-]*\.(?:png|gif|jpe?g|bmp|webp)\z/i
    ICON = /\A[A-Za-z0-9_][A-Za-z0-9_-]{0,15}\z/
    GENERATED = /\Arb[0-9a-f]{16}\.png\z/
    SMILEY_COLUMNS = %w[id_smiley code description smiley_row smiley_order hidden].freeze
    FILE_COLUMNS = %w[id_smiley smiley_set filename].freeze
    ICON_COLUMNS = %w[id_icon title filename id_board icon_order].freeze
    POST_COLUMNS = %w[id_msg id_topic id_board icon].freeze
    TOPIC_COLUMNS = %w[id_topic id_board id_first_msg].freeze
    STOCK_CODES = [":)", ";)", ":D", ";D", ">:(", ":(", ":o", "8)", "???", "::)", ":P", ":-[", ":-X", ":-\\", ":-*", ":'(", ">:D", "^-^", "O0", ":))", "C:-)", "O:-)"].freeze

    def initialize(db, engine, issue:)
      raise Invalid, "Unknown SMF artwork profile" unless %w[smf20 smf21].include?(engine)
      @db, @engine, @issue = db, engine, issue
      @columns = {}
      @linked = {}
      root = ENV["MEDIA_ROOT"]
      @root = Pathname.new(root) unless root.nil? || root.empty?
    end

    def catalog(forums:)
      return enum_for(__method__, forums: forums) unless block_given?
      read_smileys { |fields, path, variants| yield fields, path, variants }
      if icon_storage?
        icon_rows.each do |id, label, slug, board, position|
          next if board != 0 && !forums.include?(board)
          unless icon_definition?(id, label, slug, board, position)
            warn(id, "Unsafe or malformed SMF message icon omitted")
            next
          end
          yield fields("icon", id, label, [], position, true, board, 0), icon_path(slug), []
        end
      end
    end

    def links(posts:, topics:)
      return enum_for(__method__, posts: posts, topics: topics) unless block_given?
      return unless icon_storage? && needed_columns?("messages", POST_COLUMNS) && needed_columns?("topics", TOPIC_COLUMNS)
      icons = icon_rows.group_by { |row| row[2] }
      batches(posts) do |ids|
        @db.query(<<~SQL).rows.each do |id, board, slug|
          SELECT m.id_msg,m.id_board,m.icon FROM {prefix}messages m JOIN {prefix}topics t ON (t.id_topic=m.id_topic AND t.id_board=m.id_board)
          WHERE m.id_msg IN (#{ids.join(',')}) ORDER BY m.id_msg
        SQL
          icon = resolve(icons[slug], board, id)
          yield "post", id, icon if icon
        end
      end
      batches(topics) do |ids|
        @db.query(<<~SQL).rows.each do |id, first, board, slug|
          SELECT t.id_topic,m.id_msg,t.id_board,m.icon FROM {prefix}topics t JOIN {prefix}messages m
            ON (m.id_msg=t.id_first_msg AND m.id_topic=t.id_topic AND m.id_board=t.id_board)
          WHERE t.id_topic IN (#{ids.join(',')}) ORDER BY t.id_topic
        SQL
          next unless posts.include?(first)
          icon = resolve(icons[slug], board, id)
          yield "topic", id, icon if icon
        end
      end
    end

    def install(row, forums:, filename:, width:, height:)
      validate_install!(row, filename, width, height)
      if row.fetch("kind") == "smiley"
        install_smiley(row, filename) { |path| yield path }
      else
        install_icon(row, forums, filename) { |path| yield path }
      end
    end

    # icon may be a newly installed slug or a reused catalog database ID.
    # Verify both the actual native definition and the destination board.
    def link(kind:, target:, icon:)
      raise Invalid, "Invalid SMF icon link" unless %w[topic post].include?(kind) && positive?(target) && (positive?(icon) || slug?(icon))
      unless needed_columns?("messages", POST_COLUMNS) && needed_columns?("topics", TOPIC_COLUMNS) && needed_columns?("message_icons", ICON_COLUMNS)
        raise Invalid, "SMF message icon link storage unavailable"
      end
      @db.require_transactional!(%w[messages topics message_icons])
      condition = kind == "post" ? "m.id_msg=#{target}" : "t.id_topic=#{target} AND m.id_msg=t.id_first_msg"
      rows = @db.query(<<~SQL).rows
        SELECT m.id_msg,m.id_board,t.id_topic,t.id_first_msg FROM {prefix}messages m JOIN {prefix}topics t ON (m.id_topic=t.id_topic AND m.id_board=t.id_board)
        WHERE #{condition} FOR UPDATE
      SQL
      raise Invalid, "Missing or ambiguous SMF icon destination" unless rows.one?
      post, board, topic, first = rows.first
      selector = positive?(icon) ? "id_icon=#{icon}" : "BINARY filename=#{binary(icon)}"
      matches = @db.query("SELECT id_icon,title,filename,id_board,icon_order FROM {prefix}message_icons WHERE #{selector} AND id_board IN (0,#{board}) FOR UPDATE").rows
      unless matches.one? && icon_definition?(*matches.first)
        warn(target, "SMF icon missing, ambiguous or unavailable in the destination forum")
        return false
      end
      slug = matches.first[2]
      duplicates = @db.query("SELECT id_icon FROM {prefix}message_icons WHERE BINARY filename=#{binary(slug)} AND id_board IN (0,#{board}) FOR UPDATE").rows
      unless duplicates.one?
        warn(target, "Ambiguous SMF icon slug; link omitted")
        return false
      end
      # Capture both requested icons before resolving the single visible slot.
      yield post, topic, matches.first[0] if block_given? && first == post
      previous = @linked[post]
      if previous && previous[1] != slug
        warn(target, "SMF topics and first posts share one icon; explicit post icon takes precedence")
        return false if previous[0] == "post" || kind == "topic"
      end
      @db.update("messages", "id_msg", post, icon: slug)
      @linked[post] = [kind, slug] unless previous && previous[0] == "post"
      true
    end

    private

    def legacy? = @engine == "smf20"
    def warn(id, reason) = @issue.call("artwork", positive?(id) ? id : 0, reason)
    def positive?(id) = id.is_a?(Integer) && id.between?(1, 2**63 - 1)
    def number?(value, max) = value.is_a?(Integer) && value.between?(0, max)
    def literal_text?(value, max) = value.is_a?(String) && value.valid_encoding? && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
      value.length.between?(1, max) && !value.match?(/[[:cntrl:]\u2028\u2029]/) && !value.strip.empty?
    def label?(value) = literal_text?(value, 80) && !value.match?(/[<>"\u0000]/)
    def code?(value)
      return false unless literal_text?(value, 30) && !value.match?(/[[:space:]]/)
      decoded = code_identity(value)
      [value, decoded].all? { |text| text.valid_encoding? && !text.match?(/<(?:[a-zA-Z!?\/]|\s)|\[(?:\/)?[a-zA-Z][^\]]*\]|[[:cntrl:]]/) }
    end
    def filename?(value) = value.is_a?(String) && value.ascii_only? && value.bytesize <= 48 && BASENAME.match?(value) && !value.include?("..")
    def slug?(value) = value.is_a?(String) && value.ascii_only? && ICON.match?(value)
    def binary(value) = "X'#{value.b.unpack1('H*')}'"

    def fields(kind, id, label, codes, position, visible, forum, row)
      { "kind" => kind, "id" => id, "label" => label, "codes" => codes, "position" => position,
        "visible" => visible, "forum" => forum, "row" => row }
    end

    def columns(table)
      @columns[table] ||= @db.table_names.include?(table) ? @db.query("SHOW COLUMNS FROM {prefix}#{table}").rows.map(&:first) : []
    end

    def needed_columns?(table, names) = (names - columns(table)).empty?

    def batches(ids)
      ids.each_slice(BATCH) do |page|
        raise Invalid, "Invalid SMF artwork selection" unless page.all? { |id| positive?(id) }
        yield page unless page.empty?
      end
    end

    def settings
      return {} unless needed_columns?("settings", %w[variable value])
      @settings ||= @db.query(<<~SQL).rows.group_by(&:first).filter_map do |key, entries|
        SELECT variable,value FROM {prefix}settings WHERE variable IN ('smileys_dir','smiley_sets_known','smiley_sets_default','smiley_enable','messageIcons_enable','messageIconChecks_enable')
      SQL
        [key, entries.first[1]] if entries.one?
      end.to_h
    end

    # Reject redirected/custom artwork roots rather than deriving a path
    # from arbitrary configuration. The caller verifies the actual files,
    # symlinks, directory privacy, regular-file status and image payloads.
    def stock_path?(value, relative)
      return false unless value.is_a?(String) && value.valid_encoding? && !value.match?(/[\\\x00]/)
      value = value.delete_suffix("/")
      value == relative || value == "./#{relative}" || (@root && @root.absolute? && value == @root.join(relative).to_s)
    end

    def packs
      raw, default = settings.values_at("smiley_sets_known", "smiley_sets_default")
      return unless stock_path?(settings["smileys_dir"], "Smileys") && raw.is_a?(String) && raw.valid_encoding?
      names = raw.split(",", -1)
      return unless names.size.between?(1, 32) && names.all? { |name| name.ascii_only? && SET_NAME.match?(name) } &&
        names.map(&:downcase).uniq.size == names.size && names.include?(default)
      [default, *names.reject { |name| name == default }]
    end

    def smiley_storage?
      needed_columns?("smileys", SMILEY_COLUMNS + (legacy? ? ["filename"] : [])) &&
        (legacy? || needed_columns?("smiley_files", FILE_COLUMNS))
    end

    def icon_storage?
      return false unless needed_columns?("message_icons", ICON_COLUMNS)
      unless needed_columns?("themes", %w[id_theme id_member variable value])
        warn(0, "SMF default theme icon storage unavailable")
        return false
      end
      rows = @db.query("SELECT value FROM {prefix}themes WHERE id_theme=1 AND id_member=0 AND BINARY variable='theme_dir'").rows
      unless rows.one? && stock_path?(rows.first[0], "Themes/default")
        warn(0, "SMF default theme icon path unavailable or customized")
        return false
      end
      true
    end

    def icon_path(slug) = "Themes/default/images/post/#{slug}.#{legacy? ? 'gif' : 'png'}"
    def icon_rows = @db.query("SELECT id_icon,title,filename,id_board,icon_order FROM {prefix}message_icons ORDER BY id_icon").rows

    def icon_definition?(id, label, slug, board, position)
      positive?(id) && label?(label) && slug?(slug) && !%w[moved recycled].include?(slug) && number?(board, 65_535) && number?(position, 65_535)
    end

    def resolve(rows, board, source)
      matches = Array(rows).select { |row| row[3] == 0 || row[3] == board }
      if matches.one? && icon_definition?(*matches.first)
        matches.first[0]
      else
        warn(source, "SMF post icon has no unambiguous in-scope artwork definition")
        nil
      end
    end

    # SMF parsers recognize both raw codes and their HTML-escaped forms.
    # Reject exact and entity-equivalent collisions without case-folding a
    # literal code (SMF's parser itself is case-sensitive).
    def code_identity(value) = CGI.unescapeHTML(value.gsub("&#039;", "&#39;"))

    def read_smileys
      return unless smiley_storage?
      sets = packs
      unless sets
        warn(0, "SMF smiley packs unavailable or outside stock storage")
        return
      end
      rows = @db.query("SELECT #{SMILEY_COLUMNS.join(',')}#{legacy? ? ',filename' : ''} FROM {prefix}smileys ORDER BY id_smiley").rows
      valid_codes = rows.filter_map { |row| code_identity(row[1]) if code?(row[1]) }.tally
      modern_files = if !legacy?
        @db.query("SELECT id_smiley,smiley_set,filename FROM {prefix}smiley_files ORDER BY id_smiley,smiley_set").rows.group_by(&:first)
      end
      groups = {}
      rows.each do |id, code, label, row, position, hidden, filename|
        unless positive?(id) && code?(code) && valid_codes[code_identity(code)] == 1 && label?(label) &&
            number?(row, 255) && number?(position, 65_535) && [0, 1, 2].include?(hidden)
          warn(id, "Unsafe or ambiguous SMF smiley definition omitted")
          next
        end
        filenames = if legacy?
          sets.to_h { |set| [set, filename] }
        else
          Array(modern_files[id]).group_by { |entry| entry[1] }.filter_map do |set, entries|
            [set, entries.first[2]] if entries.one? && sets.include?(set)
          end.to_h
        end
        paths = sets.filter_map { |set| "Smileys/#{set}/#{filenames[set]}" if filename?(filenames[set]) }
        if paths.empty?
          warn(id, "SMF smiley has no safe configured image mapping")
          next
        end
        warn(id, "Some SMF smiley pack images are unavailable") if paths.size < sets.size
        warn(id, "SMF custom smiley parsing is disabled; enable after artwork review") if settings["smiley_enable"] != "1" && !STOCK_CODES.include?(code)
        item = fields("smiley", id, label, [code], position, hidden != 1, 0, row)
        item["popup"] = true if hidden == 2
        signature = [paths, label, row, position, hidden]
        if (existing = groups[signature])
          existing << item
        else
          groups[signature] = [item]
        end
      end
      groups.each do |(paths, *), items|
        items.each_slice(32) do |aliases|
          item = aliases.first.merge("codes" => aliases.flat_map { |entry| entry.fetch("codes") })
          yield item, paths.first, paths.drop(1)
        end
      end
    end

    def validate_install!(row, filename, width, height)
      unless row.is_a?(Hash) && %w[smiley icon].include?(row["kind"]) && positive?(row["id"]) &&
          filename.is_a?(String) && GENERATED.match?(filename) && number?(width, 192) && width.positive? &&
          number?(height, 192) && height.positive? && row["codes"].is_a?(Array) &&
          [true, false].include?(row["visible"]) && number?(row["forum"], 2**63 - 1) &&
          number?(row["position"], 2**63 - 1) && number?(row.fetch("row", 0), 2**63 - 1) &&
          (!row.key?("popup") || [true, false].include?(row["popup"]))
        raise Invalid, "Invalid SMF artwork definition or generated filename"
      end
    end

    def install_smiley(row, filename)
      id = row.fetch("id")
      sets = packs
      unless sets && smiley_storage?
        warn(id, "SMF smiley storage or configured packs unavailable")
        return
      end
      codes = row.fetch("codes")
      if !row["forum"].zero? || !label?(row["label"]) || !number?(row["position"], 65_535) || !number?(row.fetch("row", 0), 255) ||
          codes.empty? || codes.size > 32 || !codes.all? { |code| code?(code) } || codes.map { |code| code_identity(code) }.uniq.size != codes.size ||
          (row["popup"] && !row["visible"])
        warn(id, "SMF cannot safely represent this smiley definition")
        return
      end
      @db.require_transactional!(legacy? ? %w[smileys] : %w[smileys smiley_files])
      existing = @db.query("SELECT code FROM {prefix}smileys FOR UPDATE").rows.flatten.filter_map { |code| code_identity(code) if code?(code) }.to_set
      filenames = @db.query("SELECT filename FROM {prefix}#{legacy? ? 'smileys' : 'smiley_files'} WHERE LOWER(filename)=#{binary(filename.downcase)} FOR UPDATE").rows
      if codes.any? { |code| existing.include?(code_identity(code)) } || filenames.any?
        warn(id, "SMF smiley code or file conflicts with an existing definition")
        return
      end
      sets.each { |set| yield "Smileys/#{set}/#{filename}" }
      hidden = row["visible"] ? (row["popup"] ? 2 : 0) : 1
      inserted = codes.map do |code|
        attributes = { code: code, description: row.fetch("label"), smiley_row: row.fetch("row", 0), smiley_order: row.fetch("position"), hidden: hidden }
        attributes[:filename] = filename if legacy?
        smiley = @db.insert("smileys", attributes)
        if !legacy?
          raise Invalid, "SMF smiley file index exhausted" unless smiley.between?(1, 32_767)
          sets.each { |set| @db.insert("smiley_files", id_smiley: smiley, smiley_set: set, filename: filename) }
        end
        smiley
      end
      warn(id, "SMF custom smiley parsing is disabled; enable after artwork review") if settings["smiley_enable"] != "1" && (codes - STOCK_CODES).any?
      inserted.first
    end

    def install_icon(row, forums, filename)
      id = row.fetch("id")
      unless icon_storage?
        warn(id, "SMF native message icon storage unavailable")
        return
      end
      if !row["visible"] || row["codes"].any? || !label?(row["label"]) || !number?(row["position"], 65_535)
        warn(id, "SMF cannot safely represent this message icon definition")
        return
      end
      source_board = row.fetch("forum")
      board = source_board.zero? ? 0 : forums[source_board]
      unless number?(board, 65_535) && (source_board.zero? || board.positive?)
        warn(id, "SMF scoped message icon destination unavailable")
        return
      end
      unless needed_columns?("messages", POST_COLUMNS) && (board.zero? || needed_columns?("boards", ["id_board"]))
        warn(id, "SMF message icon link storage unavailable")
        return
      end
      tables = %w[message_icons messages]
      tables << "boards" if board.positive?
      @db.require_transactional!(tables)
      if board.positive? && @db.query("SELECT id_board FROM {prefix}boards WHERE id_board=#{board} FOR UPDATE").rows != [[board]]
        warn(id, "SMF scoped message icon destination unavailable")
        return
      end
      # Native post/draft columns limit slugs to 16 characters, even though
      # message_icons.filename is much wider. Never truncate existing data.
      slug = filename.delete_suffix(".png")[0, 16]
      found = @db.query("SELECT id_icon FROM {prefix}message_icons WHERE LOWER(filename)=#{binary(slug.downcase)} FOR UPDATE").rows
      if found.any? || @db.query("SELECT id_msg FROM {prefix}messages WHERE LOWER(icon)=#{binary(slug.downcase)} LIMIT 1 FOR UPDATE").rows.any?
        warn(id, "SMF generated icon slug conflicts with existing artwork or a message")
        return
      end
      yield icon_path(slug)
      @db.insert("message_icons", title: row.fetch("label"), filename: slug, id_board: board, icon_order: row.fetch("position"))
      warn(id, "SMF custom message icon picker is disabled; enable after artwork review") if settings["messageIcons_enable"] != "1"
      warn(id, "SMF message icon row layout is not supported") if row.fetch("row", 0).positive? || row["popup"]
      warn(id, "SMF custom theme icon fallback is disabled; review enabled themes") if settings["messageIconChecks_enable"] != "1"
      slug
    end
  end
end
