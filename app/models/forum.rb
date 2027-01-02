class Forum < ApplicationRecord
  include BoardOrder
  before_update :append_to_new_branch, if: -> { parent_id_changed? || category_id_changed? }

  SLOW_MODE_RANGE = 0..86_400
  validates :slow_mode_seconds, numericality: { only_integer: true, in: SLOW_MODE_RANGE }

  ACCESS_MODES = %w[inherit public members staff groups].freeze
  scope :listed_for, ->(member) { where(id: ForumAccess.for(member).ids_for(:view)) }
  scope :visible_to, ->(member) { where(id: ForumAccess.for(member).ids_for(:read)) }

  has_many :forum_grants, dependent: :delete_all
  validates :access_mode, inclusion: { in: ACCESS_MODES }
  after_save { ForumAccess.invalidate! }
  after_destroy { ForumAccess.invalidate! }
  after_rollback { ForumAccess.invalidate! }

  belongs_to :category
  belongs_to :parent, class_name: "Forum", optional: true, inverse_of: :children
  has_many :children, class_name: "Forum", foreign_key: :parent_id, inverse_of: :parent
  has_many :topics
  has_many :topic_prefixes
  has_many :posts, through: :topics

  validates :name, presence: true, length: { maximum: :name_limit }
  attribute :description, :string, default: ""
  validates :description, exclusion: { in: [nil] }, length: { maximum: :description_limit }

  def description_limit
    validation_context == :migration ? 65_535 : [300, description_in_database.to_s.length].max
  end
  validate :valid_branch, if: -> { parent_id_changed? || category_id_changed? }

  # Called while the forum is locked. Only successful publications count.
  def posting_wait(member)
    return 0 unless slow_mode_seconds.positive?

    latest = Submission.where(member_id: member.id, source_forum_id: id).maximum(:created_at)
    latest ? [(latest + slow_mode_seconds.seconds - Time.current).ceil, 0].max : 0
  end

  def start_topic(member, title, body, markup: "plain")
    transaction do
      topic = topics.create!(title: title)
      post = topic.posts.create!(member: member, body: body, markup: markup)
      Alert.publish_new_topic(post)
      topic
    end
  end

  def trail
    return [self] unless parent_id_in_database
    # A proposed location may still be awaiting confirmation. Breadcrumbs
    # should follow the saved hierarchy until the owner actually moves it.
    saved_category = self.class.where(id: id).select(:category_id)
    by_id = self.class.where(category_id: saved_category).index_by(&:id)
    path = []
    visited = Set.new
    cursor = id
    while cursor
      raise ActiveRecord::RecordNotFound unless visited.add?(cursor) && by_id.key?(cursor)
      path << by_id.fetch(cursor)
      cursor = path.last.parent_id
    end
    path.reverse
  end

  private

  def board_siblings = self.class.where(category_id: category_id, parent_id: parent_id)

  def append_to_new_branch
    siblings = board_siblings.in_board_order.lock.to_a
    siblings.each_with_index do |record, position|
      record.update_columns(position: position) if record.position != position
    end
    self.position = siblings.length
  end

  def valid_branch
    if persisted? && category_id_changed? && children.where.not(category_id: category_id).exists?
      errors.add(:category, "cannot change while this forum has children")
    end
    return unless parent_id

    parents = self.class.where(category_id: category_id).pluck(:id, :parent_id).to_h
    seen = Set.new([id])
    cursor = parent_id
    while cursor
      return errors.add(:parent, "must belong to the same category") unless parents.key?(cursor)
      return errors.add(:parent, "cannot be this forum or one of its subforums") unless seen.add?(cursor)
      cursor = parents[cursor]
    end
  end
end
