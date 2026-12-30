require_relative "native_post_bodies"
require_relative "photo_layout"
require_relative "legacy_markup"

module BoardMove
  # Only the private bridge uses attachment syntax. The public text
  # exporter has no files with which to verify a placement.
  class NativeInlinePhotos
    def initialize(db, engine, package, issue:)
      @db, @engine, @package, @issue = db, engine, package, issue
      @bodies = NativePostBodies.new(db, engine)
      @layout = PhotoLayout.new
      @images = {}
      @candidates = Set.new
    end

    attr_reader :layout

    def candidate(post, body)
      @candidates << post if body.match?(/\[attach/i)
    end

    def track_history(locations)
      @locations = locations
      @candidates.merge(locations.keys)
    end

    def check_literal(body)
      return unless @engine == "mybb18" && !@literal
      @literal = body.delete("\r").match?(/\[attachment=\d+\]/i)
    end

    def read_image(post, id, bytes)
      return unless @candidates.include?(post)
      images = @images[post] ||= {}
      images[id] = @locations.key?(post) ? Digest::SHA256.hexdigest(bytes) : nil
    end

    def export(format_proofs: {})
      @bodies.each(@candidates) do |id, text|
        images = @images.fetch(id, {})
        placements = adapter.read(post_id: id, text: text, images: images.keys, issue: @issue)
        if @locations.key?(id)
          placements += recovered(id, text, @locations.delete(id), images)
        end
        unless placements.all? { |_, _, image| images.key?(image) }
          raise Invalid, "Native photo placement lacks a verified image"
        end
        PhotoLayout.export(@package, post: id, text: text, placements: placements, engine: @engine, verified_markup: format_proofs[id])
      end
      @locations.each_key { |id| @issue.call("inline_photo", id, "Original post no longer available") }
    end

    def written_image(post, source_id, native_id, digest)
      return unless layout.image?(source_id)
      raise Invalid, "Duplicate or missing destination photo" if @images.key?(source_id) || !HistoryRecord.id?(native_id)
      @images[source_id] = [post, native_id, digest]
    end

    def apply(posts, history)
      return if layout.empty? && !@literal

      reader = BoardTransfer::Reader.new(@package.discussions)
      reader.each do |row|
        next unless row["type"] == "post"
        original = row.fetch("id")
        text = BoardTransfer.original_body(row)
        next unless layout.include?(original) || (@literal && text.delete("\r").match?(/\[attachment=\d+\]/i))
        post_id = posts.fetch(original)
        lines = layout.take(original, text, engine: "rubyboard", markup: row.fetch("markup", "plain"))
        placements = offsets(text, lines, original)
        # Rehearsal and application can assign different native IDs.
        # Report only the stable package post ID in approval decisions.
        issue = ->(kind, _post, reason) { @issue.call(kind, original, reason) }
        fallback = adapter.write(post_id: post_id, text: text, placements: placements, issue: issue)
        if @engine.start_with?("smf") && fallback.is_a?(Array) && fallback.any?
          retain_fallback(history, original, post_id, lines, fallback)
        end
      end
      raise Invalid, "Post text changed while placing photos" unless reader.digest == @package.discussion_digest
      layout.verify_complete!
    end

    private

    def adapter
      @adapter ||= if @engine == "mybb18"
        require_relative "mybb_inline_photos"
        MybbInlinePhotos.new(@db, @engine)
      elsif @engine.start_with?("smf")
        require_relative "smf_inline_photos"
        SmfInlinePhotos.new(@db, @engine)
      else
        require_relative "phpbb_inline_photos"
        PhpbbInlinePhotos.new(@db, @engine)
      end
    end

    def offsets(text, lines, original)
      placements = []
      offset = 0
      text.each_line.with_index(1) do |line, number|
        if (image = lines[number])
          post, native_id = @images[image]
          raise Invalid, "Inline image missing from this post" unless post == original
          placements << [offset, line.chomp.bytesize, native_id]
        end
        offset += line.bytesize
      end
      placements
    end

    # SMF 2.0 has no inline file syntax. An optional protected record can
    # restore the original location only while both the text and file match.
    def retain_fallback(history, original, post, lines, fallback)
      unless history.prepared?
        @issue.call("inline_photo", original, "No protected location saved. Prepare history and supply its key for return moves")
        return
      end
      files = lines.values.to_h do |image|
        _, native, digest = @images.fetch(image)
        [native, digest]
      end
      @bodies.each([post]) do |id, text|
        fallback.each do |offset, length, native|
          raise Invalid, "Unexpected photo placeholder" unless text.byteslice(offset, length) == "[Photo attached below]"
          history.save_location(id, native, offset: offset, length: length,
            text_sha256: Digest::SHA256.hexdigest(text), image_sha256: files.fetch(native))
        end
      end
    end

    def recovered(post, text, locations, images)
      digest = Digest::SHA256.hexdigest(text)
      locations.filter_map do |row|
        image, offset, length = row.values_at("image", "offset", "length")
        if digest == row["text_sha256"] && images.key?(image) && images[image] == row["image_sha256"] &&
            text.byteslice(offset, length) == "[Photo attached below]"
          [offset, length, image]
        else
          @issue.call("inline_photo", post, "Photo or post changed since the move. Placement left for review")
          nil
        end
      end
    end
  end
end
