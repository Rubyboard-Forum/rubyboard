class Topic < ApplicationRecord
  include AddonEvents::TopicEvents

  # An entirely hidden thread must not advertise its title or poll. Keep old
  # empty threads with no moderation history available for deleted permalinks.
  scope :visible_to, ->(member) {
    hidden_only = Post.unscoped.where.not(removed_at: nil).where(<<~SQL).select(:topic_id)
      NOT EXISTS (SELECT 1 FROM posts AS live
        WHERE live.topic_id = posts.topic_id AND live.removed_at IS NULL)
    SQL
    where(forum_id: Forum.visible_to(member).select(:id)).where.not(id: hidden_only)
  }

  MAX_VIEWS = 2**63 - 1

  # Count page loads without touching the latest reply date or tracking readers.
  def record_view
    self.class.where(id: id).where("view_count < ?", MAX_VIEWS).update_all("view_count = view_count + 1")
  end

  belongs_to :forum
  before_update :remove_old_prefix, if: :will_save_change_to_forum_id?
  has_many :posts, -> { order(:id) }
  has_many :post_redirects

  validates :pinned, inclusion: { in: [true] }, if: :board_pin?
  validates :title, presence: true, length: { maximum: :title_limit }

  # Imported titles can be kept or shortened when moderating a topic.
  def title_limit
    validation_context == :migration ? 255 : [120, title_in_database.to_s.length].max
  end

  scope :recent, -> { order(updated_at: :desc, id: :desc) }
  scope :listed_in, ->(forum) {
    where(forum_id: forum.id).or(where(board_pin: true)).order(board_pin: :desc, pinned: :desc).recent
  }

  scope :with_read_position, ->(member) {
    joins(sanitize_sql_array([
      "LEFT JOIN read_marks ON read_marks.topic_id = topics.id AND read_marks.member_id = ?", member.id
    ]))
  }

  def self.unread_by(member)
    visible_to(member).joins(:posts).with_read_position(member)
      .where("posts.id > COALESCE(read_marks.post_id, 0)").distinct
  end

  def first_unread(member)
    position = member.read_marks.where(topic_id: id).pick(:post_id).to_i
    posts.where("posts.id > ?", position).first
  end

  def pin_scope
    return "board" if board_pin?
    pinned? ? "forum" : "none"
  end

  private

  def remove_old_prefix
    TopicLabel.where(topic_id: id).delete_all if TopicLabel.table_exists?
  end
end
