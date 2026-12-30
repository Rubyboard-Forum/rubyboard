require "base64"
require "cgi"
require "securerandom"
require "set"
require "strscan"
require_relative "../board_transfer/phpbb_post_checksum"

module BoardMove
  # phpBB's inline attachment indices name positions in the post's complete
  # attachment list. They are neither attachment IDs nor image-only indices.
  class PhpbbInlinePhotos
    POSTS = %w[post_id topic_id post_text post_attachment bbcode_uid bbcode_bitfield].freeze
    ATTACHMENTS = %w[attach_id post_msg_id topic_id in_message is_orphan filetime real_filename extension mimetype].freeze
    ATTACH_BITFIELD = Base64.strict_encode64("\x00\x08".b).freeze
    SLOT = /(?:0|[1-9][0-9]{0,9})/
    XML_NAME = /[A-Za-z_][A-Za-z0-9_.:-]*/
    XML_ATTR = /[ \t\r\n]+(#{XML_NAME})[ \t\r\n]*=[ \t\r\n]*(?:"([^"<]*)"|'([^'<]*)')/
    XML_OPEN = /<(#{XML_NAME})((?:[ \t\r\n]+#{XML_NAME}[ \t\r\n]*=[ \t\r\n]*(?:"[^"<]*"|'[^'<]*'))*)[ \t\r\n]*(\/?)>/
    XML_CLOSE = /<\/(#{XML_NAME})[ \t\r\n]*>/
    MODERN_TOKEN = /<s>(?i:\[attachment=(#{SLOT})\])<\/s>([^<\r\n]*)<e>(?i:\[\/attachment\])<\/e><\/ATTACHMENT>/
    NATIVE_CANDIDATE = /<ATTACHMENT[ >]|<!-- ia[0-9]+ -->/
    RUBY_TOKEN = /\A\{\{photo:[1-9][0-9]{0,18}\}\}\z/n

    def initialize(db, engine)
      raise Invalid, "Unsupported phpBB inline photo profile" unless %w[phpbb30 phpbb31 phpbb32 phpbb33].include?(engine)
      @db, @engine = db, engine
    end

    def read(post_id:, text:, images:, issue:)
      return [] unless text.is_a?(String) && text.valid_encoding? && text.match?(/\[attachment=/i)
      unless available_schema?
        issue.call("inline_photo", post_id, "Native phpBB inline attachment storage unavailable")
        return []
      end

      raw, uid, bitfield, topic, attached = post_data(post_id)
      return [] unless raw.is_a?(String) && raw.valid_encoding? && raw.match?(NATIVE_CANDIDATE)
      tokens, unresolved = if modern? && raw.start_with?("<r>", "<r ", "<t>", "<t ")
        modern_tokens(raw)
      else
        legacy_tokens(raw, uid, bitfield)
      end
      if attached != 1 || tokens.empty?
        report_unresolved(issue, post_id) if unresolved || tokens.any?
        return []
      end

      slots = attachment_slots(post_id)
      ambiguous = ambiguous_times(slots)
      eligible = images.to_set
      normalized = +""
      placements = []
      cursor = 0
      tokens.each do |start, length, index|
        normalized << normalize(fragment(raw, cursor, start - cursor), uid)
        token = normalize(fragment(raw, start, length), uid)
        id, parent, orphan, time = slots[index]
        if id && orphan == 0 && parent == topic && eligible.include?(id) && !ambiguous.include?(time)
          placements << [normalized.bytesize, token.bytesize, id]
        else
          unresolved = true
        end
        normalized << token
        cursor = start + length
      end
      normalized << normalize(fragment(raw, cursor), uid)
      unless normalized == text
        report_unresolved(issue, post_id)
        return []
      end
      report_unresolved(issue, post_id) if unresolved
      placements
    end

    def write(post_id:, text:, placements:, issue:)
      return if placements.empty?
      unless available_schema?
        report_unresolved(issue, post_id)
        return
      end
      @db.require_transactional!(%w[posts attachments])
      current, _, _, topic, attached = post_data(post_id, lock: true)
      raise Invalid, "phpBB inline photo destination changed" unless current == initial_body(text)
      slots = attached == 1 ? attachment_slots(post_id, lock: true) : []
      ambiguous = ambiguous_times(slots)
      eligible = {}
      slots.each_with_index do |(id, parent, orphan, time, name, extension, mime), index|
        next unless parent == topic && orphan == 0 && !ambiguous.include?(time) && extension == "jpg" && mime == "image/jpeg"
        next unless name.is_a?(String) && name.valid_encoding? && !name.strip.empty? && !name.match?(/[[:cntrl:]]/)
        eligible[id] = [index, name]
      end

      uid = modern? ? "" : fresh_uid(text, eligible)
      output = +""
      editable = +""
      cursor = 0
      previous_end = 0
      used = Set.new
      placements.each do |offset, length, id|
        unless offset.is_a?(Integer) && length.is_a?(Integer) && offset >= previous_end && length.positive? &&
            offset + length <= text.bytesize && RUBY_TOKEN.match?(text.b.byteslice(offset, length))
          raise Invalid, "Invalid phpBB inline photo position"
        end
        previous_end = offset + length
        next unless eligible.key?(id) && used.add?(id)

        index, filename = eligible.fetch(id)
        prefix = fragment(text, cursor, offset - cursor)
        output << literal(prefix) << attachment_token(index, CGI.escapeHTML(filename), uid)
        editable << prefix << "[attachment=#{index}]#{filename}[/attachment]"
        cursor = offset + length
      end
      report_unresolved(issue, post_id) if used.size != placements.size
      return if used.empty?

      suffix = fragment(text, cursor)
      output << literal(suffix)
      editable << suffix
      output = "<r>#{output}</r>" if modern?
      @post_checksums ||= BoardTransfer::PhpbbPostChecksum.new(@db, @engine)
      fields = { post_text: output, **@post_checksums.fields(editable) }
      unless modern?
        # The stock viewtopic renderer uses the bitfield for second-pass
        # BBCode. Enable only the attachment bit and leave all editor flags
        # in their original inert-import state.
        fields.merge!(bbcode_uid: uid, bbcode_bitfield: ATTACH_BITFIELD)
      end
      @db.update("posts", "post_id", post_id, fields)
    end

    private

    def modern? = %w[phpbb32 phpbb33].include?(@engine)

    def available_schema?
      return @available_schema if defined?(@available_schema)
      @available_schema = { "posts" => POSTS, "attachments" => ATTACHMENTS }.all? do |table, fields|
        next false unless @db.table_names.include?(table)
        columns = @db.query("SELECT COLUMN_NAME FROM information_schema.columns WHERE table_schema=DATABASE() AND table_name='{prefix}#{table}'").rows.flatten
        (fields - columns).empty?
      end
    end

    def post_data(post_id, lock: false)
      @db.query(<<~SQL).rows.first || []
        SELECT post_text,bbcode_uid,bbcode_bitfield,topic_id,post_attachment FROM {prefix}posts
        WHERE post_id=#{Integer(post_id)} #{"FOR UPDATE" if lock}
      SQL
    end

    def attachment_slots(post_id, lock: false)
      # 3.0 uses upload time, while 3.1 onward uses descending attachment ID.
      # The viewtopic query includes documents and even inconsistent orphan
      # rows. Count those slots, but never assign them a portable image.
      order = @engine == "phpbb30" ? "filetime DESC" : "attach_id DESC"
      @db.query(<<~SQL).rows
        SELECT attach_id,topic_id,is_orphan,filetime,real_filename,extension,mimetype FROM {prefix}attachments
        WHERE post_msg_id=#{Integer(post_id)} AND in_message=0 ORDER BY #{order} #{"FOR UPDATE" if lock}
      SQL
    end

    def ambiguous_times(slots)
      return Set.new unless @engine == "phpbb30"
      slots.map { |row| row[3] }.tally.select { |_, count| count > 1 }.keys.to_set
    end

    def legacy_tokens(raw, uid, bitfield)
      begin
        attached = bitfield.is_a?(String) && Base64.strict_decode64(bitfield).getbyte(1).to_i & 8 == 8
      rescue ArgumentError
        attached = false
      end
      return [[], true] unless uid.is_a?(String) && /\A[a-z0-9]{1,8}\z/.match?(uid) && attached

      suffix = Regexp.escape(uid)
      pattern = /\[attachment=(#{SLOT}):#{suffix}\]<!-- ia\1 -->[^<\r\n]*<!-- ia\1 -->\[\/attachment:#{suffix}\]/n
      tokens = []
      raw.b.scan(pattern) do
        match = Regexp.last_match
        tokens << [match.begin(0), match[0].bytesize, match[1].to_i]
      end
      [tokens, raw.scan(/<!-- ia[0-9]+ -->/).size != tokens.size * 2]
    end

    def modern_tokens(raw)
      scanner = StringScanner.new(raw)
      stack, tokens = [], []
      root = nil
      unresolved = false
      until scanner.eos?
        start = scanner.pos
        if scanner.scan(XML_OPEN)
          name, attributes, closed = scanner[1], scanner[2], scanner[3] == "/"
          if stack.empty?
            return [[], true] if root || !%w[r t].include?(name) || closed
            root = name
          end
          if name == "ATTACHMENT"
            attrs = attributes.scan(XML_ATTR).map { |key, double, single| [key, double || single] }
            attrs = attrs.to_h if attrs.size == 2 && attrs.map(&:first).sort == %w[filename index]
            if !closed && root == "r" && (stack & %w[s e i CODE QUOTE]).empty? && attrs.is_a?(Hash) && scanner.scan(MODERN_TOKEN)
              if attrs.fetch("index") == scanner[1] && CGI.unescapeHTML(attrs.fetch("filename")) == CGI.unescapeHTML(scanner[2])
                tokens << [start, scanner.pos - start, scanner[1].to_i]
              else
                unresolved = true
              end
              next
            end
            unresolved = true
          end
          stack << name unless closed
          return [[], true] if stack.size > 256
        elsif scanner.scan(XML_CLOSE)
          return [[], true] if stack.empty? || stack.pop != scanner[1]
        elsif scanner.scan(/[^<]+/)
          return [[], true] if stack.empty?
        else
          return [[], true]
        end
      end
      root && stack.empty? ? [tokens, unresolved] : [[], true]
    end

    def fragment(text, start, length = text.bytesize - start)
      result = text.byteslice(start, length)
      raise Invalid, "Invalid phpBB inline photo text boundary" unless result && result.valid_encoding?
      result
    end

    def normalize(text, uid)
      value = text.gsub(/<br\s*\/?>\n?/i, "\n").gsub(/<[^<>]*>/, "")
      value = value.gsub(":#{uid}]", "]") if uid && !uid.empty?
      CGI.unescapeHTML(value)
    end

    def literal(text)
      escaped = CGI.escapeHTML(text)
      modern? ? escaped.gsub("\n", "<br/>\n") : escaped
    end

    def initial_body(text)
      escaped = literal(text)
      modern? ? "<t>#{escaped}</t>" : escaped
    end

    def fresh_uid(text, eligible)
      loop do
        uid = SecureRandom.hex(4)
        return uid unless text.include?(":#{uid}") || eligible.any? { |_, (_, name)| name.include?(":#{uid}") }
      end
    end

    def attachment_token(index, filename, uid)
      if modern?
        %(<ATTACHMENT filename="#{filename}" index="#{index}"><s>[attachment=#{index}]</s>#{filename}<e>[/attachment]</e></ATTACHMENT>)
      else
        "[attachment=#{index}:#{uid}]<!-- ia#{index} -->#{filename}<!-- ia#{index} -->[/attachment:#{uid}]"
      end
    end

    def report_unresolved(issue, post_id)
      issue.call("inline_photo", post_id, "Unresolved phpBB inline attachment placement retained as text")
    end
  end
end
