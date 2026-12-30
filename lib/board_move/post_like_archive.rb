module BoardMove
  class PostLikeArchive
    def self.export(package)
      PostThank.where(post_id: Post.select(:id)).find_each do |record|
        package.add(PostLikes::KIND, post: record.post_id, member: record.member_id, time: record.created_at.to_i)
      end
    end

    def self.restore!(likes, source:, authors:)
      links = ImportReference.where(source: source, kind: "post")
      count = 0
      likes.records.each_slice(250) do |page|
        posts = links.where(original_id: page.map { |(post, _), _| post }).pluck(:original_id, :local_id).to_h
        expected = page.map do |(post, member), row|
          { post_id: posts.fetch(post), member_id: authors.fetch(member), created_at: Time.at(row.fetch("time")).utc }
        end
        ids = PostThank.insert_all!(expected, returning: [:id]).rows.flatten
        rows = PostThank.where(id: ids).pluck(:post_id, :member_id, :created_at)
        unless rows.sort == expected.map { |entry| entry.values_at(:post_id, :member_id, :created_at) }.sort
          raise Invalid, "Post thanks changed during import"
        end
        count += rows.size
      end
      count
    rescue KeyError
      raise Invalid, "Missing post or member for thanks"
    end
  end
end
