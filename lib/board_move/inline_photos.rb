module BoardMove
  # The renderer decides which RubyBoard markers are real placements.
  # Native input needs matching declarations from its own stock parser.
  class InlinePhotos
    def self.export(package)
      posts = Post.where(id: PostImage.select(:post_id)).where("body LIKE ?", "%{{photo:%")
      posts.find_in_batches(batch_size: 100) do |batch|
        owners = PostImage.where(post_id: batch.map(&:id)).pluck(:id, :post_id).to_h
        batch.each do |post|
          placements = PostMarkup.photo_placements(post.body, post.markup).filter_map do |offset, id|
            if owners[id] == post.id
              [offset, "{{photo:#{id}}}".bytesize, id]
            else
              package.add("issue", kind: "inline_photo", id: post.id, reason: "Photo unavailable for this post")
              nil
            end
          end
          PhotoLayout.export(package, post: post.id, text: post.body, placements: placements, engine: "rubyboard", markup: post.markup)
        end
      end
    end

    def self.remap!(source, engine: "rubyboard", trusted: engine == "rubyboard", layout: PhotoLayout.new, issues: [], formats: nil)
      new(source, engine, trusted, layout, issues, formats).remap!
    end

    def initialize(source, engine, trusted, layout, issues, formats = nil)
      @formats = formats
      @references = ImportReference.where(source: source)
      @engine, @trusted, @layout, @issues = engine, trusted, layout, issues
      @placed = 0
    end

    def remap!
      @references.where(kind: "post").in_batches(of: 250) do |batch|
        ids = batch.pluck(:local_id, :original_id).to_h
        posts = Post.where(id: ids.keys)
        linked = ids.filter_map { |local, old| local if @layout.include?(old) }
        needed = posts.where("body LIKE ?", "%{{photo:%").or(posts.where(id: linked))
        owners = PostImage.where(post_id: needed.select(:id)).pluck(:id, :post_id).to_h
        photos = Hash.new { |hash, post_id| hash[post_id] = {} }
        @references.where(kind: "image", local_id: owners.keys).pluck(:original_id, :local_id).each do |old, local|
          photos[owners.fetch(local)][old] = local
        end
        needed.each do |post|
          remap_post(post, ids.fetch(post.id), photos[post.id])
        end
      end
      @layout.verify_complete!
      @placed
    end

    private

    def remap_post(post, original, photos)
      lines = @layout.take(original, post.body, engine: @engine, markup: post.markup, verified_markup: @formats&.mode(original))
      text = translate_markers(post, photos)
      if text.size > 100_000
        issue(original, "Shortened unavailable markers to keep the full post")
        text = translate_markers(post, photos, compact: true)
      end
      if text.size > 100_000
        issue(original, "Moved photos below the post to keep its full text")
        text = translate_markers(post, {}, compact: true)
      end
      text = place_originals(post, original, text, lines, photos) if lines.any?
      post.update_column(:body, text) if text != post.body
    end

    # A literal marker in a native post must stay inert even if its number
    # happens to match a new local photo. Never replace text inside code.
    def translate_markers(post, photos, compact: false)
      body = post.body
      return body unless body.include?("{{photo:")
      cursor = 0
      output = +""
      PostMarkup.photo_placements(body, post.markup).each do |offset, id|
        local = photos[id] if @trusted
        output << body.byteslice(cursor...offset)
        if local
          output << "{{photo:#{local}}}"
        else
          output << (compact ? "{{image:#{id}}}" : "{{photo-unavailable:#{id}}}")
        end
        cursor = offset + "{{photo:#{id}}}".bytesize
      end
      output << body.byteslice(cursor..)
    end

    def place_originals(post, original, text, lines, photos)
      parts = text.lines
      previous = {}
      lines.each do |number, id|
        unless photos[id]
          held = @references.where(kind: "attachment", original_id: id).select(:local_id)
          raise Invalid, "Inline photo belongs to another post or is missing" unless PostAttachment.held.exists?(id: held, post_id: post.id)
          issue(original, "Photo is held for file review")
          next
        end
        next if @trusted
        previous[number] = parts.fetch(number - 1)
        suffix = previous[number].end_with?("\n") ? "\n" : ""
        parts[number - 1] = "{{photo:#{photos.fetch(id)}}}#{suffix}"
      end

      rendered = parts.join
      if rendered.size > 100_000
        issue(original, "Kept the original text at the post length limit. Photos remain attached below")
        return text
      end
      placements = PostMarkup.photo_placements(rendered, post.markup).to_h
      offset = 0
      parts.each_with_index do |line, index|
        number = index + 1
        id = lines[number]
        if id && photos[id]
          if placements[offset] == photos[id]
            @placed += 1
          else
            # A malformed earlier block may make the remainder literal.
            # There is no reason to reject the file or discard the post.
            parts[index] = previous[number] if previous.key?(number)
            issue(original, "Post formatting prevents this placement. Photo remains attached below")
          end
        end
        offset += line.bytesize
      end
      parts.join
    end

    def issue(original, reason)
      @issues << { "kind" => "inline_photo", "id" => original, "reason" => reason }
    end
  end
end
