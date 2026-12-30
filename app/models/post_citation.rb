class PostCitation < ApplicationRecord
  belongs_to :post
  belongs_to :quoted_post, class_name: "Post"

  validates :byte_offset, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :body_sha256, format: { with: /\A[0-9a-f]{64}\z/ }

  # An offset belongs to one exact revision. Recheck access to every quoted
  # post together, including posts moved out of the reader's forums.
  def self.for_page(posts, member)
    candidates = posts.select { |post| post.markup == "bbcode" }.index_by(&:id)
    return {} if candidates.empty?

    rows = where(post_id: candidates.keys, quoted_post_id: Post.visible_to(member).select(:id))
      .pluck(:post_id, :quoted_post_id, :byte_offset, :body_sha256)
    digests = {}
    rows.each_with_object({}) do |(id, target, offset, expected), links|
      digests[id] ||= Digest::SHA256.hexdigest(candidates.fetch(id).body)
      next unless digests[id] == expected

      (links[id] ||= {})[offset] = target
    end
  end
end
