module PostReplies
  extend ActiveSupport::Concern

  included do
    belongs_to :reply_to, ->(child) { where(topic_id: child.topic_id) }, class_name: "Post", optional: true
    validate :check_reply_link, if: -> { has_attribute?(:reply_to_id) }

    # Post numbers count only the visible rows in the current topic. Resolve
    # permalinks through PostsController so page size changes don't break them.
    scope :numbered, -> {
      select(<<~SQL.squish)
        posts.*, (SELECT COUNT(*) FROM posts AS earlier
          WHERE earlier.topic_id = posts.topic_id AND earlier.removed_at IS NULL
          AND earlier.id <= posts.id) AS reply_number
      SQL
    }
  end

  class_methods do
    def reply_links? = column_names.include?("reply_to_id")

    # The caller has already checked visibility of the children. Recheck
    # both sides together in case a split or removal happened in between.
    def reply_links_for(posts, numbered: false)
      return {} unless reply_links?
      children = posts.select do |post|
        post.has_attribute?(:reply_to_id) && post.reply_to_id && !(post.has_attribute?(:removed_at) && post.removed?)
      end.index_by(&:id)
      return {} if children.empty?

      parents = numbered ? self.numbered : select("posts.*")
      join = <<~SQL.squish
        INNER JOIN posts AS replies ON replies.reply_to_id = posts.id
          AND replies.topic_id = posts.topic_id AND replies.id <> posts.id
          AND replies.removed_at IS NULL
      SQL
      matches = parents.joins(join).where(replies: { id: children.keys }).select("replies.id AS child_id")
      matches.each_with_object({}) do |parent, links|
        child = children.fetch(parent.child_id)
        links[child.id] = parent if child.topic_id == parent.topic_id && child.reply_to_id == parent.id
      end
    end
  end

  private

  def check_reply_link
    if association_cached?(:reply_to) && association(:reply_to).target&.new_record?
      return errors.add(:base, :invalid_reply_target)
    end
    return unless reply_to_id && (will_save_change_to_reply_to_id? || will_save_change_to_topic_id?)

    candidates = Post.where(topic_id: topic_id, id: reply_to_id)
    if id
      # Legacy imports need not have sequential IDs. UNION (not UNION ALL)
      # terminates even on malformed historical cycles. Hidden intermediate
      # posts still count when checking whether restoring them could loop.
      candidates = candidates.where(<<~SQL, reply_to_id, id)
        (WITH RECURSIVE ancestors(id) AS (
          SELECT CAST(? AS BIGINT) UNION SELECT p.reply_to_id FROM posts p JOIN ancestors a ON p.id = a.id
        ) SELECT EXISTS (SELECT 1 FROM ancestors WHERE id IS NULL)
             AND NOT EXISTS (SELECT 1 FROM ancestors WHERE id = ?))
      SQL
    end
    errors.add(:base, :invalid_reply_target) unless candidates.exists?
  end
end
