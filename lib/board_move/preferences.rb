module BoardMove
  class Preferences
    PAIRS = {
      "ignore" => ["MemberIgnore", :ignored_id],
      "block" => ["MessageBlock", :blocked_id],
      "archive" => ["ConversationArchive", :peer_id],
      "quiet" => ["ConversationIgnore", :peer_id]
    }.freeze
    FORUMS = { "watch" => "ForumWatch", "mute" => "ForumMute" }.freeze

    def self.export(package)
      PAIRS.each do |kind, (model, key)|
        model.constantize.find_each do |record|
          package.add("preference", kind: kind, member: record.member_id, peer: record[key])
        end
      end
      FORUMS.each do |kind, model|
        model.constantize.find_each do |record|
          package.add("preference", kind: kind, member: record.member_id, forum: record.forum_id)
        end
      end
      ReadMark.find_in_batches do |batch|
        posts = Post.where(id: batch.map(&:post_id)).index_by(&:id)
        batch.each do |mark|
          post = posts[mark.post_id]
          next package.add("issue", kind: "read", id: mark.id, reason: "post no longer available") unless post && post.topic_id == mark.topic_id
          package.add("preference", kind: "read", member: mark.member_id, topic: mark.topic_id, post: mark.post_id, time: post.created_at.to_i)
        end
      end
    end

    def initialize(source)
      @refs = ImportReference.where(source: source)
    end

    def apply(row)
      user = local("author", row.fetch("member"))
      kind = row.fetch("kind")
      if PAIRS.key?(kind)
        model, key = PAIRS.fetch(kind)
        peer = local("author", row.fetch("peer"))
        raise Invalid, "Invalid self-reference" if user == peer
        model.constantize.create!(member_id: user, key => peer)
      elsif FORUMS.key?(kind)
        FORUMS.fetch(kind).constantize.create!(member_id: user, forum_id: local("forum", row["forum"]))
      elsif kind == "read"
        post = Post.find(local("post", row.fetch("post")))
        raise Invalid, "Wrong read position" unless post.topic_id == local("topic", row["topic"])
        ReadMark.create!(member_id: user, topic_id: post.topic_id, post_id: post.id)
      else
        raise Invalid, "Unknown preference"
      end
    end

    private

    def local(kind, id)
      raise Invalid, "Invalid #{kind} reference" unless id.is_a?(Integer) && id.positive?
      @refs.find_by!(kind: kind, original_id: id).local_id
    end
  end
end
