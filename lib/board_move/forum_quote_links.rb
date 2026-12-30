require "cgi"
require "set"
require "strscan"

module BoardMove
  # The stock forum editors include a post ID and date in their linked
  # quote headers. Private-message quotes have a different format. Only
  # resolve genuine native post headers and independently verify attribution.
  class ForumQuoteLinks
    BR = /<br\s*\/?>\n?/i
    LINK_HINT = /\b(?:pid=|link=(?:msg|topic|threadid|board)=)/i
    SMF_SHORT = /\A\[quote author=(?<author>[^\[\]\r\n]+?) link=msg=(?<id>[1-9]\d{0,9}) date=(?<time>[1-9]\d{0,9})\]\z/i
    SMF_LONG = /\A\[quote author=(?<author>[^\[\]\r\n]+?) link=topic=(?<topic>[1-9]\d{0,9})\.msg(?<id>[1-9]\d{0,9})#msg\k<id> date=(?<time>[1-9]\d{0,9})\]\z/i
    MYBB = /\A\[quote=(?<delimiter>["'])(?<author>[^\[\]\r\n]+?)\k<delimiter> pid='(?<id>[1-9]\d{0,9})' dateline='(?<time>[1-9]\d{0,9})'\]\z/i
    # MyBB's [attachment=N] is a self-contained file marker. It creates no
    # enclosing context and cannot suppress a following discussion quote.
    PROTECTED = %w[code php nobbc noparse pre html url iurl email ftp img flash video youtube attach spoiler].freeze
    BBC = /\[(?<closing>\/?)(?<name>quote|#{PROTECTED.join('|')})(?=[=\s\]])[^\[\]\r\n]{0,4096}\]?/i
    HTML = %r{<(?<closing>/?)(?<name>code|pre|samp|kbd|textarea|script|style|xmp)(?=[\s>])[^<>\r\n]{0,4096}>}i
    FENCE = /^[ \t]*(?<marker>`{3,}|~{3,})[^\r\n]*/
    TOKEN = /#{FENCE}|<!--|-->|#{HTML}|#{BBC}/i

    def initialize(db, engine)
      raise Invalid, "Unsupported native forum quote profile" unless %w[smf20 smf21 mybb18].include?(engine)
      @db, @engine = db, engine
    end

    # Offsets refer to the exact string from BoardTransfer::Source#plain_text.
    # In SMF, numerically escaped literal brackets can decode into a header
    # identical to a genuine later quote. Scan raw delimiters with incremental
    # decoded byte positions instead of searching normalized text for a header.
    def read(post_id:, text:, issue:)
      return [] unless text.is_a?(String) && text.valid_encoding? && text.match?(/\[quote/i) && text.match?(LINK_HINT)
      reasons = Set.new
      unless native_id?(post_id) && schema_available?
        issue.call("quote_ref", post_id, "Native post quote storage unavailable")
        return []
      end
      raw, enabled = source_body(post_id)
      unless raw.is_a?(String) && raw.valid_encoding?
        issue.call("quote_ref", post_id, "Native post quote body unavailable")
        return []
      end
      raw = raw.gsub(BR, "\n") if smf?
      unless decode(raw) == text
        issue.call("quote_ref", post_id, "Native quote text did not match the discussion export")
        return []
      end
      candidates = scan(raw, reasons)
      if candidates.any? && !enabled
        reasons << "Native post quote rendering disabled; link left for review"
        candidates.clear
      end
      if candidates.any? && smf? && html_enabled? && raw.match?(/&lt;/i)
        reasons << "Native HTML context cannot safely resolve post quotes; links left for review"
        candidates.clear
      end
      targets = target_posts(candidates.map { |row| row.fetch(:id) }.uniq)
      resolved = candidates.filter_map { |candidate| verify(candidate, targets[candidate[:id]], reasons) }
      reasons.each { |reason| issue.call("quote_ref", post_id, reason) }
      resolved.sort
    end

    private

    def smf? = @engine.start_with?("smf")
    def native_id?(id) = id.is_a?(Integer) && id.between?(1, 2**32 - 1)
    def decode(text) = smf? ? CGI.unescapeHTML(text) : text

    def schema_available?
      required = smf? ? %w[messages topics boards members settings] : %w[posts threads forums users]
      (required - @db.table_names).empty?
    end

    def settings
      @settings ||= @db.query("SELECT variable,value FROM {prefix}settings WHERE variable IN ('enableBBC','disabledBBC','enablePostHTML')").rows.to_h
    end

    def html_enabled? = ![nil, "", "0"].include?(settings["enablePostHTML"])

    def source_body(post_id)
      if smf?
        body = @db.query("SELECT body FROM {prefix}messages WHERE id_msg=#{post_id} AND approved=1").rows.dig(0, 0)
        enabled = settings["enableBBC"] == "1" && !settings["disabledBBC"].to_s.downcase.split(",").map(&:strip).include?("quote")
        [body, enabled]
      else
        body, mycode = @db.query(<<~SQL).rows.first
          SELECT p.message,f.allowmycode FROM {prefix}posts p JOIN {prefix}forums f ON p.fid=f.fid
          WHERE p.pid=#{post_id} AND p.visible=1
        SQL
        [body, mycode == 1]
      end
    end

    def scan(raw, reasons)
      scanner = StringScanner.new(raw, fixed_anchor: true)
      cursor = 0
      decoded_offset = 0
      last_decoded = nil
      frames = []
      candidates = []
      protected = nil
      fence = nil
      comment = false
      while scanner.scan_until(TOKEN)
        token = scanner.matched
        start = scanner.pos - scanner.matched_size
        prefix = decode(raw.byteslice(cursor, start - cursor))
        decoded_offset += prefix.bytesize
        previous = prefix.empty? ? last_decoded : prefix.getbyte(-1)
        offset = decoded_offset
        decoded_token = decode(token)
        decoded_offset += decoded_token.bytesize
        last_decoded = decoded_token.getbyte(-1)
        cursor = scanner.pos

        if comment
          comment = false if token == "-->"
          next
        end
        if fence
          marker = FENCE.match(token)&.[](:marker)
          fence = nil if marker && marker.start_with?(fence)
          next
        end
        if protected
          match = protected.first == :html ? HTML.match(token) : BBC.match(token)
          protected = nil if match && match[:closing] == "/" && match[:name].casecmp?(protected.last)
          next
        end
        if (match = FENCE.match(token))
          fence = match[:marker]
        elsif token == "<!--"
          comment = true
        elsif (match = HTML.match(token))
          protected = [:html, match[:name]] if match[:closing].empty?
        elsif (match = BBC.match(token))
          name = match[:name].downcase
          if name != "quote"
            protected = [:bbc, name] if match[:closing].empty?
          elsif previous != 92 && previous != 91 # escaped backslash/bracket examples
            if token.casecmp?("[/quote]")
              finish_quote(raw, start, frames, candidates, reasons)
            elsif match[:closing].empty?
              unless token.end_with?("]")
                reasons << "Malformed native post quote header; link left for review" if token.match?(LINK_HINT)
                protected = [:bbc, "quote"]
                next
              end
              parsed = quote_header(token, offset, reasons)
              frames << { start: scanner.pos, candidate: parsed, nested: [] }
            end
          end
        end
      end
      if frames.any? { |frame| frame[:candidate] || frame[:nested].any? }
        reasons << "Unclosed native post quote; link left for review"
      end
      candidates
    end

    def finish_quote(raw, ending, frames, candidates, reasons)
      frame = frames.pop
      return unless frame
      group = frame[:nested]
      if frame[:candidate]
        if decode(raw.byteslice(frame[:start], ending - frame[:start])).strip.empty?
          reasons << "Empty native post quote; link left for review"
        else
          group.unshift(frame[:candidate])
        end
      end
      (frames.empty? ? candidates : frames.last[:nested]).concat(group)
    end

    def quote_header(token, offset, reasons)
      # MyBB's quote generator chooses single or double author quotes while
      # pid/dateline themselves use single quotes. SMF 2.1 also understands
      # the long topic link left by upgrades from 2.0.
      match = if @engine == "mybb18"
        MYBB.match(token)
      elsif @engine == "smf21"
        SMF_SHORT.match(token) || SMF_LONG.match(token)
      else
        SMF_LONG.match(token)
      end
      unless match
        reasons << "Unsupported native post quote header; link left for review" if token.match?(LINK_HINT)
        return
      end
      author = decode(match[:author])
      id, time = match[:id].to_i, match[:time].to_i
      topic = match.names.include?("topic") ? match[:topic].to_i : nil
      if !native_id?(id) || !native_id?(time) || (topic && !native_id?(topic)) || !valid_author?(author, match)
        reasons << "Ambiguous native post quote header; link left for review"
        return
      end
      { offset: offset, id: id, time: time, topic: topic, author: author }
    end

    def valid_author?(author, match)
      return false if author.empty? || author.match?(/[\[\]\p{Cntrl}]/)
      if smf?
        match[:author].bytesize <= 192 && !author.match?(/(?:\A|\s)(?:author|link|date)=/i)
      else
        # MyBB's stock quote callback searches for pid/dateline anywhere in
        # the concatenated author and metadata, including inside the name.
        author.bytesize <= 255 && !author.include?(match[:delimiter]) && !author.match?(/(?:pid|dateline)\s*=/i)
      end
    end

    def target_posts(ids)
      result = {}
      ids.each_slice(250) do |page|
        list = page.join(",")
        sql = if smf?
          <<~SQL
            SELECT m.id_msg,m.poster_time,m.id_topic,m.poster_name,u.real_name
            FROM {prefix}messages m JOIN {prefix}topics t ON m.id_topic=t.id_topic AND m.id_board=t.id_board
            JOIN {prefix}boards b ON m.id_board=b.id_board LEFT JOIN {prefix}members u ON m.id_member=u.id_member
            WHERE m.id_msg IN (#{list}) AND m.approved=1 AND t.approved=1 AND b.redirect=''
          SQL
        else
          <<~SQL
            SELECT p.pid,p.dateline,p.tid,p.username,u.username
            FROM {prefix}posts p JOIN {prefix}threads t ON p.tid=t.tid AND p.fid=t.fid
            JOIN {prefix}forums f ON p.fid=f.fid LEFT JOIN {prefix}users u ON p.uid=u.uid
            WHERE p.pid IN (#{list}) AND p.visible=1 AND t.visible=1 AND t.closed NOT LIKE 'moved|%'
              AND f.type='f' AND f.linkto=''
          SQL
        end
        @db.query(sql).rows.each { |id, time, topic, stored, current| result[id] = [time, topic, stored, current] }
      end
      result
    end

    def verify(candidate, target, reasons)
      unless target
        reasons << "Quoted native post unavailable; link left for review"
        return
      end
      time, topic, stored, current = target
      unless time == candidate[:time] && (!candidate[:topic] || topic == candidate[:topic])
        reasons << "Native post quote date or topic differs; link left for review"
        return
      end
      names = [stored, current].compact.map { |name| decode(name) }.reject(&:empty?)
      unless names.include?(candidate[:author])
        reasons << "Native post quote author differs; link left for review"
        return
      end
      if current && !current.empty? && decode(current) != candidate[:author]
        reasons << "Native post quote author differs from current display name; original attribution retained"
      end
      [candidate[:offset], candidate[:id]]
    end
  end
end
