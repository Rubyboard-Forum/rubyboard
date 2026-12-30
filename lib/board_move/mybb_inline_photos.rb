require "set"

module BoardMove
  # MyBB 1.8 calls get_post_attachments after parse_message, even in a
  # plain-text forum. The number is the attachment's aid, never its position.
  class MybbInlinePhotos
    TOKEN = /\[attachment=([0-9]+)\]/in
    # The parser removes CRs before matching. Escape the opening bracket of
    # typed tokens only, preserving the visible text and all original bytes
    # outside those brackets. Numeric entities survive MyBB's parse_html.
    LITERAL = /\[(?=\r*#{"attachment=".chars.join('\r*')}\r*[1-9](?:\r*[0-9]){0,9}\r*\])/in
    MAX_BODY = 65_535 # Stock posts.message is TEXT.

    def initialize(db, engine)
      raise Invalid, "Expected MyBB 1.8" unless engine == "mybb18"
      @db = db
    end

    def read(post_id:, text:, images:, issue:)
      body = text.b
      return [] unless TOKEN.match?(body)

      ids = Set.new
      if images.any? && enabled? && source_matches?(post_id, body)
        eligible = images.to_set
        rows = @db.query("SELECT aid FROM {prefix}attachments WHERE pid=#{Integer(post_id)} AND visible=1").rows
        rows.each { |(id)| ids << id.to_s if eligible.include?(id) }
      end
      placements = []
      unresolved = false
      body.scan(TOKEN) do
        token = Regexp.last_match
        if ids.include?(token[1])
          placements << [token.begin(0), token[0].bytesize, token[1].to_i]
        else
          unresolved = true
        end
      end
      issue.call("inline_photo", post_id, "Unresolved MyBB attachment marker retained as text") if unresolved
      placements
    end

    # Called after NativeMedia has created the attachments, inside the same
    # rollback or apply transaction. Recheck ownership before binding IDs.
    def write(post_id:, text:, placements:, issue:)
      body = text.b
      return if placements.empty? && !LITERAL.match?(body)

      @transactional ||= @db.require_transactional!(%w[posts])
      @media_transactional ||= @db.require_transactional!(%w[attachments]) if placements.any?
      current, count = @db.query(<<~SQL).rows.first
        SELECT p.message,t.attachmentcount FROM {prefix}posts p
        JOIN {prefix}threads t ON t.tid=p.tid AND t.fid=p.fid
        JOIN {prefix}forums f ON f.fid=p.fid
        WHERE p.pid=#{Integer(post_id)} AND p.visible=1 AND t.visible=1 AND t.closed NOT LIKE 'moved|%'
          AND f.allowhtml=0 AND f.allowmycode=0 FOR UPDATE
      SQL
      raise Invalid, "MyBB inline photo destination changed" unless current && current.b == body

      photos = placements.any? && count.positive? && enabled? ? destination_images(post_id) : {}
      used = Set.new
      output = +"".b
      cursor = 0
      placements.each do |offset, length, id|
        unless offset.is_a?(Integer) && length.is_a?(Integer) && offset >= cursor && length.positive? && offset + length <= body.bytesize &&
            body.byteslice(offset, length).match?(/\A\{\{photo:[1-9][0-9]*\}\}\z/n)
          raise Invalid, "Invalid MyBB photo position"
        end
        next unless photos.key?(id)

        output << literal(body.byteslice(cursor...offset)) << "[attachment=#{id}]"
        cursor = offset + length
        used << id
      end
      output << literal(body.byteslice(cursor..))
      if placements.any? { |_, _, id| !used.include?(id) }
        issue.call("inline_photo", post_id, "Unavailable MyBB photo placement retained as text")
      end
      if LITERAL.match?(body)
        issue.call("inline_photo", post_id, "Typed MyBB attachment markers escaped for display as text")
      end
      if output.bytesize > MAX_BODY && used.any?
        output = literal(body)
        used.clear
        issue.call("inline_photo", post_id, "MyBB post too long for inline markers; photos retained as attachments")
      end
      return if output == body
      raise Invalid, "Escaping attachment literals exceeds MyBB post capacity" if output.bytesize > MAX_BODY

      # MyBB uses SMALL to serve the original to readers with download rights
      # when there is no separate thumbnail. Keep existing previews and the
      # administrator's explicit download-only setting intact.
      if used.any? && settings["attachthumbnails"] == "yes"
        used.each do |id|
          @db.update("attachments", "aid", id, thumbnail: "SMALL") if photos.fetch(id) == ""
        end
      elsif used.any? && settings["attachthumbnails"] != "no"
        issue.call("inline_photo", post_id, "MyBB is configured to display attachment links")
      end
      @db.update("posts", "pid", post_id, message: output.force_encoding(Encoding::UTF_8))
      nil
    end

    private

    def settings
      @settings ||= @db.query(<<~SQL).rows.to_h
        SELECT name,value FROM {prefix}settings WHERE name IN ('enableattachments','attachthumbnails')
      SQL
    end

    def enabled?
      @db.table_names.include?("settings") && settings["enableattachments"] == "1"
    end

    def source_matches?(post_id, body)
      stored = @db.query(<<~SQL).rows.dig(0, 0)
        SELECT p.message FROM {prefix}posts p
        JOIN {prefix}threads t ON t.tid=p.tid AND t.fid=p.fid
        JOIN {prefix}forums f ON f.fid=p.fid
        WHERE p.pid=#{Integer(post_id)} AND p.visible=1 AND t.visible=1 AND t.closed NOT LIKE 'moved|%'
          AND t.attachmentcount>0 AND f.allowhtml=0
      SQL
      stored&.b == body
    end

    def destination_images(post_id)
      @db.query(<<~SQL).rows.to_h
        SELECT aid,thumbnail FROM {prefix}attachments WHERE pid=#{Integer(post_id)} AND visible=1
          AND filetype='image/jpeg' AND LOWER(filename) LIKE '%.jpg' FOR UPDATE
      SQL
    end

    def literal(text)
      text.gsub(LITERAL, "&#91;")
    end
  end
end
