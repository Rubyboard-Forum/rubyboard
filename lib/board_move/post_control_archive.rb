module BoardMove
  # A reply can precede its parent in a restored thread. Apply links after
  # every post ID is known, including IDs saved by an earlier checkpoint.
  class PostControlArchive
    def self.export(package)
      Post.select(:id, :topic_id, :removed_at, :reply_to_id, *PostControls::FLAGS).find_in_batches(batch_size: 400) do |posts|
        parents = Post.reply_links_for(posts)
        posts.each do |post|
          parent = parents[post.id]
          if post.reply_to_id && !parent
            package.add("issue", kind: PostControls::KIND, id: post.id, reason: "Parent unavailable in this discussion. Reply kept separately")
          end
          package.add(PostControls::KIND, post: post.id, reply_to: parent&.id || 0,
            **post.attributes.slice(*PostControls::FLAGS))
        end
      end
    end

    def initialize(source, controls)
      @references = ImportReference.where(source: source, kind: "post")
      @controls = controls
    end

    def restore!
      counts = { "verified" => 0, "locked" => 0, "uncounted" => 0, "signature_hidden" => 0, "linked" => 0 }
      @controls.records.each_slice(250) do |page|
        original = page.to_h
        targets = original.values.filter_map { |values| values["reply_to"].nonzero? }
        ids = @references.where(original_id: original.keys + targets).pluck(:original_id, :local_id).to_h
        current = Post.where(id: ids.values).pluck(:id, :topic_id).to_h
        expected = {}
        original.each do |key, fields|
          local = ids.fetch(key)
          parent = fields.fetch("reply_to")
          if parent.positive?
            target = ids.fetch(parent)
            raise Invalid, "Reply target moved" unless current.fetch(local) == current.fetch(target)
            updated = Post.where(id: local, reply_to_id: nil).update_all(reply_to_id: target)
            raise Invalid, "Reply changed before reconciliation" unless updated == 1
            counts["linked"] += 1
          end
          counts["locked"] += 1 if fields["edit_locked"]
          counts["uncounted"] += 1 unless fields["counted"]
          counts["signature_hidden"] += 1 unless fields["show_signature"]
          expected[local] = [*fields.values_at(*PostControls::FLAGS), (ids.fetch(parent) if parent.positive?)]
        end
        actual = Post.where(id: expected.keys).pluck(:id, *PostControls::FLAGS, :reply_to_id)
        unless actual.to_h { |id, *values| [id, values] } == expected
          raise Invalid, "Changed individual post controls"
        end
        counts["verified"] += actual.size
      end
      counts
    rescue KeyError
      raise Invalid, "Missing post or reply reference"
    end
  end
end
