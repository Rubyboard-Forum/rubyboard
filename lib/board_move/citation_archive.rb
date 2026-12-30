module BoardMove
  class CitationArchive
    def self.export(package)
      quoted = PostCitation.where(post_id: Post.select(:id))
      Post.where(id: quoted.select(:post_id)).find_in_batches(batch_size: 100) do |batch|
        rows = quoted.where(post_id: batch.map(&:id)).group_by(&:post_id)
        targets = Post.where(id: rows.values.flatten.map(&:quoted_post_id)).pluck(:id).to_set
        batch.each do |post|
          digest = Digest::SHA256.hexdigest(post.body)
          offsets = PostMarkup.quote_offsets(post.body, post.markup).to_set
          links = {}
          rows.fetch(post.id).each do |row|
            if row.body_sha256 == digest && offsets.include?(row.byte_offset) && targets.include?(row.quoted_post_id)
              links[row.byte_offset] = row.quoted_post_id
            else
              package.add("issue", kind: "quote_ref", id: post.id, reason: "Changed quote or unavailable quoted post")
            end
          end
          QuoteReferences.export(package, post: post.id, text: post.body, links: links)
        end
      end
    end

    def initialize(source, issues)
      @posts = ImportReference.where(source: source, kind: "post")
      @links = QuoteReferences.new
      @issues = issues
    end

    def add(row) = @links.add(row)

    # Verify the reviewed bytes before replacing photo numbers. Repeat the
    # position check with the renderer on the final stored text afterwards.
    def verify!
      batches do |posts, ids, local|
        posts.each do |post|
          original = ids.fetch(post.id)
          @links.visit(original, post.body) do |row, _, _|
            raise Invalid, "Missing quoted post" unless local.key?(row.fetch("target"))
          end
        end
      end
    end

    def apply!
      batches do |posts, ids, local|
        posts.each do |post|
          original = ids.fetch(post.id)
          offsets = PostMarkup.quote_offsets(post.body, post.markup).to_set
          digest = Digest::SHA256.hexdigest(post.body)
          @links.visit(original, post.body, verify: false) do |row, offset, _|
            if offsets.include?(offset)
              PostCitation.create!(post_id: post.id, quoted_post_id: local.fetch(row.fetch("target")),
                byte_offset: offset, body_sha256: digest)
            else
              @issues << { "kind" => "quote_ref", "id" => original, "reason" => "Quotation could not be linked in this format" }
            end
          end
        end
      end
    end

    private

    def batches
      @links.post_ids.each_slice(100) do |keys|
        needed = keys + keys.flat_map { |id| @links.targets(id) }
        local = @posts.where(original_id: needed.uniq).pluck(:original_id, :local_id).to_h
        ids = local.slice(*keys).invert
        posts = Post.where(id: ids.keys).to_a
        raise Invalid, "Unknown quoting post" unless posts.size == keys.size
        yield posts, ids, local
      end
    end
  end
end
