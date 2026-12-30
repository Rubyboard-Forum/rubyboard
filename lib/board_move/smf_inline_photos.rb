require "cgi"
require "set"

module BoardMove
  # SMF 2.1's stock attach BBC uses the actual id_attach, not a file's
  # ordinal on the post. SMF 2.0 has no stock inline attachment BBC.
  class SmfInlinePhotos
    MENTION = /\[\/?attach(?=[=\s\]])/i
    ATTACH_LINE = /\A\[attach(?<parameters>[^\[\]\r\n]*)\](?<caption>[^\[\]\r\n]*)\[\/attach\]\z/i
    MARKER = /\A\{\{photo:[1-9]\d{0,18}\}\}\z/
    BR = /<br\s*\/?>\n?/i
    FALLBACK = "[Photo attached below]".freeze
    UNAVAILABLE = "[Photo placement unavailable]".freeze
    # Track enclosing tags conservatively. Only a standalone top-level
    # attachment is representable by RubyBoard's inline photo marker.
    BBC_TAGS = %w[abbr acronym anchor attach b bdo black blue center chrissy code color cowsay email flash float font ftp
      glow green html i img iurl justify kissy left li list ltr me member move nobbc php pre quote red right rtl s
      shadow size sub sup table td time tr tt u url white youtube].to_set.freeze
    LITERAL_CONTEXTS = %w[attach code html nobbc php pre img email url iurl ftp flash time youtube].to_set.freeze
    CONTEXT_TAG = /\[([*@+x#o0])\]|\[(\/?)([a-z][a-z0-9]*)(?=[=\s\]])[^\[\]\r\n]*\]?/i

    def initialize(db, engine)
      raise Invalid, "Unsupported SMF inline photo profile" unless %w[smf20 smf21].include?(engine)
      @db, @engine = db, engine
    end

    def read(post_id:, text:, images:, issue:)
      return [] unless text.is_a?(String) && text.valid_encoding? && text.match?(MENTION)
      unless native_id?(post_id) && @db.table_names.include?("messages")
        warn(issue, post_id, "native inline photo post unavailable")
        return []
      end
      raw = stored_body(post_id)
      unless raw.is_a?(String) && raw.valid_encoding? && normalize(raw) == text
        warn(issue, post_id, "native inline photo text did not match the discussion export")
        return []
      end
      # Numeric entities and escaped bracket spellings can resemble real BBC
      # after the discussion reader's decoding. Only inspect literal native
      # delimiters, and never activate any normalized-only lookalikes.
      return [] unless raw.match?(MENTION)
      unless inline_enabled?
        warn(issue, post_id, "stock native inline photo rendering unavailable; original text retained")
        return []
      end
      lines = raw.gsub(BR, "\n")
      html_enabled = ![nil, "", "0"].include?(setting("enablePostHTML"))
      if lines.include?("<") || (html_enabled && lines.match?(/&lt;/i))
        warn(issue, post_id, "native HTML context cannot safely preserve inline photo placement; original text retained")
        return []
      end

      eligible = photos(post_id, images)
      stack = []
      offset = 0
      placements = []
      unresolved = false
      resized = false
      lines.each_line do |line|
        content = line.end_with?("\r\n") ? line.delete_suffix("\r\n") : line.delete_suffix("\n")
        normalized = CGI.unescapeHTML(line)
        if content.match?(MENTION)
          match = stack.empty? && ATTACH_LINE.match(content)
          parameters = match && attachment_parameters(match[:parameters])
          photo = parameters && eligible[parameters["id"].to_i]
          caption = match && CGI.unescapeHTML(match[:caption])
          if photo && (caption.empty? || caption == CGI.unescapeHTML(photo)) && !CGI.unescapeHTML(content).match?(/[\r\n]/)
            placements << [offset, CGI.unescapeHTML(content).bytesize, parameters["id"].to_i]
            resized ||= parameters.key?("width") || parameters.key?("height")
          else
            unresolved = true
          end
        end
        track_context(content, stack)
        offset += normalized.bytesize
      end
      warn(issue, post_id, "native inline photo placement, caption or attachment unavailable; original text retained") if unresolved
      warn(issue, post_id, "native inline photo dimensions omitted") if resized
      placements
    end

    def write(post_id:, text:, placements:, issue:)
      return if placements == []
      unless native_id?(post_id) && valid_placements?(text, placements) && (%w[messages attachments] - @db.table_names).empty?
        warn(issue, post_id, "invalid inline photo placement; original text retained")
        return
      end
      @db.require_transactional!(%w[messages attachments])
      unless stored_body(post_id) == escape(text)
        warn(issue, post_id, "native inline photo text did not match the discussion write")
        return
      end

      eligible = photos(post_id, placements.map(&:last))
      enabled = inline_enabled?
      native = +""
      fallback = []
      cursor = 0
      normalized_offset = 0
      unresolved = false
      placements.each do |offset, length, id|
        prefix = text.byteslice(cursor, offset - cursor)
        native << escape(prefix)
        normalized_offset += prefix.bytesize
        if !eligible.key?(id)
          native << escape(UNAVAILABLE)
          normalized_offset += UNAVAILABLE.bytesize
          unresolved = true
        elsif enabled
          token = "[attach id=#{id}][/attach]"
          native << token
          normalized_offset += token.bytesize
        else
          native << escape(FALLBACK)
          fallback << [normalized_offset, FALLBACK.bytesize, id]
          normalized_offset += FALLBACK.bytesize
        end
        cursor = offset + length
      end
      native << escape(text.byteslice(cursor..))
      @db.update("messages", "id_msg", post_id, body: native)
      warn(issue, post_id, "native inline photo attachment unavailable; placement omitted") if unresolved
      if fallback.any?
        warn(issue, post_id, "stock native inline photo rendering unavailable; photos retained as attachments")
        fallback
      end
    end

    private

    def native_id?(id) = id.is_a?(Integer) && id.between?(1, 2**32 - 1)

    def stored_body(id)
      @db.query("SELECT body FROM {prefix}messages WHERE id_msg=#{id} AND approved=1").rows.dig(0, 0)
    end

    # Match the discussion bridge's exact transformations so offsets refer
    # to the exported UTF-8 bytes and the rest of the destination body remains
    # escaped exactly as if an ordinary discussion was copied.
    def normalize(body) = CGI.unescapeHTML(body.gsub(BR, "\n"))

    def escape(body) = CGI.escapeHTML(body).gsub("[", "&#91;").gsub("]", "&#93;").gsub("\n", "<br>")

    def setting(key)
      @settings ||= if @db.table_names.include?("settings")
        @db.query("SELECT variable,value FROM {prefix}settings WHERE variable IN ('attachmentEnable','enableBBC','disabledBBC','enablePostHTML')").rows.to_h
      else
        {}
      end
      @settings[key]
    end

    def inline_enabled?
      @engine == "smf21" && %w[1 2].include?(setting("attachmentEnable")) && setting("enableBBC") == "1" &&
        !setting("disabledBBC").to_s.downcase.split(",").map(&:strip).include?("attach")
    end

    def photos(post_id, ids)
      ids = ids.select { |id| native_id?(id) }.to_set
      return {} if ids.empty? || !@db.table_names.include?("attachments")
      @db.query(<<~SQL).rows.to_h.select { |id, _| ids.include?(id) }
        SELECT id_attach,filename FROM {prefix}attachments WHERE id_msg=#{post_id}
          AND attachment_type=0 AND approved=1 AND width>0 AND height>0
      SQL
    end

    def attachment_parameters(raw)
      return if raw.bytesize > 512 || !raw.start_with?(" ") || raw.match?(/[\t\r\n\f\v]/)
      parameters = {}
      raw.split.each do |parameter|
        key, value = parameter.split("=", 2)
        return if parameters.key?(key)
        case key
        when "id", "width", "height"
          return unless value&.match?(/\A[1-9]\d{0,9}\z/) && native_id?(value.to_i)
        when "display"
          return unless value == "embed"
        else
          return
        end
        parameters[key] = value
      end
      parameters if parameters.key?("id")
    end

    def track_context(line, stack)
      line.to_enum(:scan, CONTEXT_TAG).each do
        match = Regexp.last_match
        item, closing, name = match.captures
        name = name&.downcase
        if LITERAL_CONTEXTS.include?(stack.last)
          stack.pop if closing == "/" && name == stack.last
          next
        end
        if item
          stack << "list" unless stack.include?("list")
        elsif BBC_TAGS.include?(name)
          if closing == "/"
            stack.pop if stack.last == name
          else
            stack << name
          end
        end
      end
    end

    def valid_placements?(text, placements)
      return false unless text.is_a?(String) && text.valid_encoding? && placements.is_a?(Array)
      cursor = 0
      placements.all? do |placement|
        next false unless placement.is_a?(Array) && placement.size == 3
        offset, length, id = placement
        next false unless offset.is_a?(Integer) && length.is_a?(Integer) && offset >= cursor && length.positive? &&
          offset + length <= text.bytesize && native_id?(id)
        marker = text.byteslice(offset, length)
        ending = offset + length
        next false unless marker.valid_encoding? && marker.match?(MARKER) &&
          (offset.zero? || text.getbyte(offset - 1) == 10) && (ending == text.bytesize || text.getbyte(ending) == 10 || text.byteslice(ending, 2) == "\r\n")
        cursor = ending
        true
      end
    end

    def warn(issue, post_id, reason) = issue.call("inline_photo", post_id, reason)
  end
end
