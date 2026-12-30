require "cgi"
require "json"
require "strscan"
require_relative "mail_item"

module BoardMove
  # In 2.0 a label ID is a zero-based position in the recipient's member
  # record. In 2.1 a globally numbered label still belongs to exactly one
  # member. Never infer label ownership from a message ID alone.
  class SmfMailLabels
    LABEL_TABLES = %w[pm_labels pm_labeled_messages].freeze
    MAX_LABELS = 32
    MAX_LABEL_LENGTH = 100
    PAGE = 250
    MAX_NATIVE_LABEL = 4_294_967_295
    ENTITY = /&(?:amp|lt|gt|quot|apos|#\d{1,7}|#[xX][0-9a-fA-F]{1,6});/

    def initialize(db, engine)
      @db, @engine = db, engine
      @charsets = {}
      @columns = {}
    end

    # Labels belong to the mailbox, not to an individual delivery. Export
    # unambiguous definitions even if no retained message has that label.
    def each_folder(members:, issue:)
      return enum_for(__method__, members: members, issue: issue) unless block_given?
      return unless folder_schema?
      members.each_slice(PAGE) do |page|
        ids = page.select { |id| valid_id?(id) }.uniq
        next if ids.empty?
        owners = ids.join(",")
        if legacy?
          @db.query(<<~SQL).rows.each do |member, raw|
            SELECT id_member,message_labels FROM {prefix}members
            WHERE id_member IN (#{owners}) AND OCTET_LENGTH(message_labels)>0 ORDER BY id_member
          SQL
            definitions = legacy_definitions(raw)
            if definitions
              export_definitions(member, definitions, issue: issue) { |name| yield member, name }
            else
              folder_warning(issue, member, "invalid native label definitions omitted")
            end
          end
        else
          after = nil
          member = nil
          definitions = []
          present = false
          loop do
            cursor = after ? "AND (l.id_member,l.id_label)>(#{after.join(',')})" : ""
            rows = @db.query(<<~SQL).rows
              SELECT l.id_member,l.id_label,l.name,m.id_member FROM {prefix}pm_labels l
              LEFT JOIN {prefix}members m ON m.id_member=l.id_member
              WHERE l.id_member IN (#{owners}) #{cursor} ORDER BY l.id_member,l.id_label LIMIT #{PAGE}
            SQL
            break if rows.empty?
            rows.each do |owner, id, name, actual_owner|
              if !member.nil? && member != owner
                export_folder_owner(member, definitions, present, members, issue) { |name| yield member, name }
                definitions = []
              end
              member, present = owner, valid_id?(owner) && actual_owner == owner
              definitions << [id, name]
            end
            after = rows.last.take(2)
          end
          unless member.nil?
            export_folder_owner(member, definitions, present, members, issue) { |name| yield member, name }
          end
        end
      end
    end

    def install_folder(member:, name:, issue:)
      begin
        MailItem.validate_labels!([name])
      rescue Invalid
        return folder_warning(issue, member, "invalid private label name")
      end
      unless valid_id?(member) && folder_schema? && assignment_schema?
        return folder_warning(issue, member, "native label owner or storage unavailable")
      end
      begin
        require_label_transaction!
      rescue BoardTransfer::Invalid
        return folder_warning(issue, member, "native label storage must be transactional")
      end
      report = ->(_, _, reason) { folder_warning(issue, member, reason) }
      definitions = locked_definitions(member)
      return folder_warning(issue, member, "native label owner unavailable or definitions invalid") unless definitions
      existing = matching_label(definitions, name)
      return true if existing.is_a?(Integer)
      return folder_warning(issue, member, "native label definition ambiguous or unsafe") if existing == :unsafe
      encoded = encoded_label(name)
      return folder_warning(issue, member, "native label text exceeds editor or storage capacity") unless encoded
      if legacy?
        install_legacy(member, definitions, [encoded], inbox: false, id: member, issue: report, assign: false)
      else
        !create_modern(member, encoded, member, report).nil?
      end
    end

    def prepare_read(ids, deliveries)
      @definitions = {}
      @labeled = {}
      if legacy?
        owners = deliveries.values.flatten(1).filter_map do |_, member, _, removed, _, folder|
          member if removed == 0 && folder != "-1"
        end.uniq
        owners.each_slice(1000) do |members|
          @db.query("SELECT id_member,message_labels FROM {prefix}members WHERE id_member IN (#{members.join(',')})").rows.each do |member, names|
            @definitions[member] = names.split(",", -1) if names.is_a?(String) && names.valid_encoding?
          end
        end
      elsif tables_available?
        @labeled = @db.query(<<~SQL).rows.group_by { |pm, member, _| [pm, member] }
          SELECT pl.id_pm,l.id_member,l.name FROM {prefix}pm_labeled_messages pl
          JOIN {prefix}pm_labels l ON l.id_label=pl.id_label
          JOIN {prefix}pm_recipients r ON r.id_pm=pl.id_pm AND r.id_member=l.id_member AND r.deleted=0
          WHERE pl.id_pm IN (#{ids}) ORDER BY l.id_label
        SQL
        @labeled.keys.map(&:last).uniq.each_slice(1000) do |members|
          @db.query("SELECT id_member,name FROM {prefix}pm_labels WHERE id_member IN (#{members.join(',')}) ORDER BY id_label").rows.each do |member, name|
            (@definitions[member] ||= []) << name
          end
        end
      end
    end

    def read(copy, id, folder, decode:, issue:)
      return unless copy.fetch("kept")
      member = copy.fetch("member")
      if legacy?
        indices = folder.is_a?(String) && folder.valid_encoding? ? folder.split(",", -1) : []
        inbox = indices.delete("-1")
        raw = indices.map do |index|
          @definitions.fetch(member, [])[index.to_i] if /\A(?:0|[1-9][0-9]{0,8})\z/.match?(index)
        end
      else
        inbox = folder == 1
        raw = @labeled.fetch([id, member], []).map(&:last)
        warn(issue, id, "invalid native inbox flag") unless [0, 1].include?(folder)
      end
      defined_names = @definitions.fetch(member, []).filter_map { |value| decode_label(value) }.tally
      names = raw.filter_map do |value|
        name = decode_label(value)
        name if name && defined_names[name] == 1
      end.uniq
      if names.size != raw.size
        warn(issue, id, "invalid, missing or repeated custom label omitted")
      end
      if names.size > MAX_LABELS
        warn(issue, id, "custom label set exceeds transfer capacity; omitted")
        names = []
      end
      copy["labels"] = names if names.any?
      if !inbox && names.any?
        copy["inbox"] = false
      elsif !inbox
        warn(issue, id, "native out-of-inbox placement lacks representable labels; retained copy kept")
      end
    end

    def prepare_write(row)
      copies = row.fetch("recipients")
      return unless copies.any? { |copy| copy.fetch("kept") && copy["labels"].is_a?(Array) && copy["labels"].any? }
      if legacy?
        @db.require_transactional!(%w[members pm_recipients])
      elsif copies.size == 1 && tables_available?
        @db.require_transactional!(LABEL_TABLES)
      end
    end

    # Return native recipient fields, plus any label links to insert after
    # the delivery row. The caller's transaction owns all label changes.
    def write(copy, id, multiple:, issue:)
      defaults = legacy? ? { labels: "-1" } : { in_inbox: 1 }
      return [defaults, []] unless copy.fetch("kept")

      names = copy.fetch("labels", [])
      if !names.is_a?(Array) || names.size > MAX_LABELS || names.uniq.size != names.size
        warn(issue, id, "invalid custom label set omitted")
        names = []
      end
      if names.any?
        if !legacy? && multiple
          # Stock 2.1's label counts join all pm_recipients by message ID.
          # Creating a label can expose other deliveries/read counts (BCC
          # or deleted recipients included) to its owner.
          warn(issue, id, "custom labels omitted for multi-recipient SMF 2.1 privacy")
          names = []
        elsif !legacy? && !tables_available?
          warn(issue, id, "native custom label tables unavailable")
          names = []
        end
      end
      encoded = names.filter_map { |name| encoded_label(name) }
      warn(issue, id, "custom label text exceeds native capacity or encoding; omitted") if encoded.size != names.size
      inbox = copy["inbox"] != false
      fields, links = if encoded.empty?
        [defaults, []]
      elsif legacy?
        [legacy_write(copy.fetch("member"), encoded, inbox, id, issue), []]
      else
        links = modern_write(copy.fetch("member"), encoded, id, issue)
        [{ in_inbox: inbox || links.empty? ? 1 : 0 }, links]
      end
      archived = legacy? ? !fields.fetch(:labels).split(",").include?("-1") : fields.fetch(:in_inbox).zero?
      warn(issue, id, "custom mailbox placement omitted; retained in inbox") if !inbox && !archived
      [fields, links]
    end

    def attach(pm, label_ids)
      label_ids.each { |label| @db.insert("pm_labeled_messages", id_pm: pm, id_label: label) }
    end

    private

    def legacy? = @engine == "smf20"
    def tables_available? = LABEL_TABLES.all? { |table| @db.table_names.include?(table) }

    def warn(issue, id, reason) = issue.call("message_metadata", id, reason)

    def folder_warning(issue, member, reason)
      issue.call("mail_folder", valid_id?(member) ? member : 0, reason)
      false
    end

    def valid_id?(id) = id.is_a?(Integer) && id.between?(1, MAX_NATIVE_LABEL)
    def valid_definition_id?(id) = legacy? ? id.is_a?(Integer) && id.between?(0, MAX_NATIVE_LABEL) : valid_id?(id)

    def columns(table)
      @columns[table] ||= @db.query(<<~SQL).rows.flatten
        SELECT column_name FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'
      SQL
    end

    def has_columns?(table, names) = (names - columns(table)).empty?

    def unique_key?(table, key)
      @db.query(<<~SQL).rows.any?
        SELECT index_name FROM information_schema.statistics
        WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}' AND non_unique=0
        GROUP BY index_name HAVING COUNT(*)=1 AND MAX(column_name)='#{key}' LIMIT 1
      SQL
    end

    def folder_schema?
      return @folder_schema if defined?(@folder_schema)
      @folder_schema = has_columns?("members", ["id_member"]) && unique_key?("members", "id_member") &&
        if legacy?
          has_columns?("members", ["message_labels"])
        else
          has_columns?("pm_labels", %w[id_label id_member name]) && unique_key?("pm_labels", "id_label")
        end
    end

    def assignment_schema?
      if legacy?
        has_columns?("pm_recipients", %w[id_member labels])
      else
        has_columns?("pm_labeled_messages", %w[id_label id_pm])
      end
    end

    def require_label_transaction!
      tables = legacy? ? %w[members pm_recipients] : ["members", *LABEL_TABLES]
      tables << "pm_rules" if @db.table_names.include?("pm_rules")
      @db.require_transactional!(tables)
    end

    def legacy_definitions(raw)
      return unless raw.is_a?(String) && raw.valid_encoding? && raw.bytesize <= 65_535
      raw.split(",", -1).each_with_index.map { |name, index| [index, name] }
    end

    def export_folder_owner(member, definitions, present, members, issue)
      if present && members.include?(member)
        export_definitions(member, definitions, issue: issue) { |name| yield name }
      else
        folder_warning(issue, member, "native label owner unavailable or excluded")
      end
    end

    def export_definitions(member, definitions, issue:)
      names = definitions.filter_map { |id, raw| decode_label(raw) if valid_definition_id?(id) }
      counts = names.tally
      valid = names.select { |name| counts[name] == 1 }
      folder_warning(issue, member, "invalid, special or ambiguous native label omitted") if valid.size != definitions.size
      valid.each { |name| yield name }
    end

    def valid_label?(name)
      name.is_a?(String) && name.valid_encoding? && name.length.between?(1, MAX_LABEL_LENGTH) &&
        name == name.strip && !name.match?(/[[:cntrl:]]/) && name.match?(/[^[:space:]]/)
    end

    # Native labels are already HTML escaped, and commas in 2.0 are encoded
    # before the name is inserted into the positional list. Decode once.
    # Unknown references and malformed numeric entities are ambiguous.
    def decode_label(raw)
      return unless raw.is_a?(String) && raw.valid_encoding? && !raw.match?(/[<>"]/)
      return if raw.gsub(ENTITY, "").include?("&")
      valid = true
      name = raw.gsub(ENTITY) do |entity|
        if entity.start_with?("&#")
          digits = entity[2...-1]
          point = digits.match?(/\A[xX]/) ? digits[1..].hex : digits.to_i
          unless point.between?(1, 0x10ffff) && !point.between?(0xd800, 0xdfff)
            valid = false
            next entity
          end
          [point].pack("U")
        else
          CGI.unescapeHTML(entity)
        end
      end
      name if valid && valid_label?(name)
    end

    def encoded_label(name)
      return unless valid_label?(name) && name.length <= 30
      # Stock message-list templates also use label names in JS literals.
      text = CGI.escapeHTML(name).gsub(",", "&#044;").gsub("\\", "&#092;")
        .gsub("\u2028", "&#8232;").gsub("\u2029", "&#8233;")
      # SMF's editor strlen counts HTML entities as one character; the
      # 2.1 VARCHAR(30) storage still limits the escaped bytes/characters.
      return if !legacy? && text.length > 30
      if legacy?
        text if fits?("members", "message_labels", text, bytes: 65_535)
      else
        text if fits?("pm_labels", "name", text)
      end
    end

    def locked_definitions(member)
      return unless valid_id?(member) && folder_schema? && assignment_schema?
      fields = legacy? ? "id_member,message_labels" : "id_member"
      owner = @db.query("SELECT #{fields} FROM {prefix}members WHERE id_member=#{member} FOR UPDATE")
      return unless owner.in_transaction? && owner.rows.one?
      if legacy?
        legacy_definitions(owner.rows.first.last)
      else
        @db.query("SELECT id_label,name FROM {prefix}pm_labels WHERE id_member=#{member} ORDER BY id_label FOR UPDATE").rows
      end
    end

    def matching_label(definitions, name)
      return :unsafe unless name
      decoded = definitions.map { |id, raw| [id, decode_label(raw), raw] }
      return :unsafe if decoded.any? { |id, label, _| !valid_definition_id?(id) || !label }
      matches = decoded.select { |_, label, _| label == name }
      return :unsafe if matches.size > 1
      return if matches.empty?
      id, _, raw = matches.first
      # Unescaped backslashes and Unicode line separators are unsafe
      # in the stock message-list script even if HTML renders them.
      return :unsafe if raw.match?(/[\\\u2028\u2029]/)
      id
    end

    def legacy_write(member, names, inbox, id, issue)
      definitions = locked_definitions(member)
      unless definitions
        warn(issue, id, "native label definitions unavailable; omitted")
        return { labels: "-1" }
      end
      install_legacy(member, definitions, names, inbox: inbox, id: id, issue: issue, assign: true)
    end

    def install_legacy(member, definitions, names, inbox:, id:, issue:, assign:)
      original = definitions.map(&:last).join(",")
      indices = []
      new_ids = []
      names.each do |raw|
        existing = matching_label(definitions, decode_label(raw))
        if existing == :unsafe
          warn(issue, id, "native label definition ambiguous or unsafe; omitted")
          return assign ? { labels: "-1" } : false
        end
        if existing.nil?
          existing = definitions.length
          definitions << [existing, raw]
          new_ids << existing
        end
        indices << existing
      end
      indices.unshift(-1) if inbox
      links = indices.join(",")
      list = definitions.map(&:last).join(",")
      if (assign && links.length > 60) || !fits?("members", "message_labels", list, bytes: 65_535)
        warn(issue, id, "custom label assignment exceeds native capacity; omitted")
        return assign ? { labels: "-1" } : false
      end
      if new_ids.any? && !unreferenced_legacy_ids?(member, new_ids)
        warn(issue, id, "native positional label IDs may already reference mail or rules; omitted")
        return assign ? { labels: "-1" } : false
      end
      @db.update("members", "id_member", member, message_labels: list) if list != original
      assign ? { labels: links } : true
    end

    def modern_write(member, names, id, issue)
      definitions = locked_definitions(member)
      unless definitions
        warn(issue, id, "native label definitions unavailable; omitted")
        return []
      end
      names.filter_map do |raw|
        label = matching_label(definitions, decode_label(raw))
        if label == :unsafe
          warn(issue, id, "native label definition ambiguous or unsafe; omitted")
          next
        end
        if label.nil?
          label = create_modern(member, raw, id, issue)
          definitions << [label, raw] if label
        end
        label
      end
    end

    # SMF 2.0 has no way to skip the next positional ID without inventing
    # an additional folder. An orphaned or malformed reference must never
    # become a live label on any existing copy, including a deleted one.
    def unreferenced_legacy_ids?(member, ids)
      begin
        require_label_transaction!
      rescue BoardTransfer::Invalid
        return false
      end
      rows = @db.query("SELECT DISTINCT labels FROM {prefix}pm_recipients WHERE id_member=#{member} FOR UPDATE").rows.flatten
      return false unless rows.all? do |raw|
        raw.is_a?(String) && raw.valid_encoding? && !raw.empty? &&
          raw.split(",", -1).all? { |label| /\A(?:-1|0|[1-9]\d{0,9})\z/.match?(label) && !ids.include?(label.to_i) }
      end
      rules = rule_ids(member)
      rules && (rules & ids).empty?
    end

    # The new global ID is only known after INSERT. Check inside the same
    # transaction and undo that insert if orphan links or rules use it.
    def create_modern(member, raw, id, issue)
      begin
        require_label_transaction!
      rescue BoardTransfer::Invalid
        warn(issue, id, "native label storage must be transactional; omitted")
        return
      end
      rules = rule_ids(member)
      unless rules
        warn(issue, id, "native label rule references unavailable; omitted")
        return
      end
      @db.query("SAVEPOINT rubyboard_smf_label")
      label = @db.insert("pm_labels", id_member: member, name: raw)
      if !valid_id?(label) || rules.include?(label) ||
          @db.query("SELECT id_label FROM {prefix}pm_labeled_messages WHERE id_label=#{Integer(label)} LIMIT 1 FOR UPDATE").rows.any?
        @db.query("ROLLBACK TO SAVEPOINT rubyboard_smf_label")
        @db.query("RELEASE SAVEPOINT rubyboard_smf_label")
        warn(issue, id, "native label ID may already reference mail or rules; omitted")
        return
      end
      @db.query("RELEASE SAVEPOINT rubyboard_smf_label")
      label
    end

    def rule_ids(member)
      return [] unless @db.table_names.include?("pm_rules")
      return unless has_columns?("pm_rules", %w[id_member actions])
      rows = @db.query("SELECT actions FROM {prefix}pm_rules WHERE id_member=#{member} FOR UPDATE").rows.flatten
      ids = []
      rows.each do |raw|
        return unless raw.is_a?(String) && raw.valid_encoding? && raw.bytesize <= 65_535
        parsed = legacy? ? legacy_rule_ids(raw) : modern_rule_ids(raw)
        return unless parsed
        ids.concat(parsed)
      end
      ids
    end

    def modern_rule_ids(raw)
      actions = JSON.parse(raw, max_nesting: 3, allow_duplicate_key: false)
      if actions.is_a?(Hash) && actions.keys.all? { |key| /\A(?:0|[1-9]\d{0,3})\z/.match?(key) }
        actions = actions.values
      end
      return unless actions.is_a?(Array) && actions.all? do |action|
        action.is_a?(Hash) && action.keys.sort == %w[t v] && %w[lab del].include?(action["t"]) && action["v"].is_a?(Integer)
      end
      actions.filter_map { |action| action["v"] if action["t"] == "lab" }
    rescue JSON::ParserError
      nil
    end

    # The stock 2.0 rule writer emits only integer-indexed scalar action
    # arrays. Parse exactly that bounded grammar, without PHP deserialization.
    def legacy_rule_ids(raw)
      scanner = StringScanner.new(raw)
      return unless scanner.scan(/a:(\d{1,3}):\{/)
      length = scanner[1].to_i
      ids, keys = [], []
      length.times do
        return unless scanner.scan(/i:(\d{1,4});a:2:\{s:1:"t";s:3:"(lab|del)";s:1:"v";i:(-?\d{1,10});\}/)
        key, kind, value = scanner[1].to_i, scanner[2], scanner[3].to_i
        return if keys.include?(key)
        keys << key
        ids << value if kind == "lab"
      end
      ids if scanner.scan(/\}/) && scanner.eos?
    end

    def fits?(table, column, value, bytes: nil)
      charset, length = @charsets.fetch([table, column]) do
        @charsets[[table, column]] = @db.query(<<~SQL).rows.first
          SELECT CHARACTER_SET_NAME,CHARACTER_MAXIMUM_LENGTH FROM information_schema.columns WHERE table_schema=DATABASE()
          AND table_name='{prefix}#{table}' AND column_name='#{column}'
        SQL
      end
      return false unless length && value.length <= length
      if charset == "utf8mb4" || %w[utf8 utf8mb3].include?(charset)
        return false if charset != "utf8mb4" && value.codepoints.any? { |point| point > 0xffff }
        return !bytes || value.bytesize <= bytes
      end
      return false unless charset&.match?(/\A[a-zA-Z0-9_]+\z/)

      converted = "CONVERT(CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4) USING #{charset})"
      decoded, length = @db.query("SELECT CONVERT(#{converted} USING utf8mb4),OCTET_LENGTH(#{converted})").rows.first
      decoded == value && (!bytes || length <= bytes)
    end
  end
end
