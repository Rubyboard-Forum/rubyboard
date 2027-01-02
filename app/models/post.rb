class Post < ApplicationRecord
  include AddonEvents::PostEvents
  # Public associations, quotes, counters, read marks and search must all
  # omit hidden posts, including when a caller starts from topic.posts.
  default_scope { where(removed_at: nil) }
  scope :with_removed, -> { unscope(where: :removed_at) }
  scope :removed, -> { with_removed.where.not(removed_at: nil) }
  belongs_to :removal_event, class_name: "ModerationEvent", optional: true
  def removed? = removed_at.present?

  scope :visible_to, ->(member) { where(topic_id: Topic.visible_to(member).select(:id)) }
  scope :counted, -> { where(counted: true) }

  serialize :render_source, coder: JSON
  encrypts :render_source
  attr_readonly :render_source

  def rendering_options
    { smileys_enabled: !has_attribute?(:smileys_enabled) || smileys_enabled?,
      auto_links_enabled: !has_attribute?(:auto_links_enabled) || auto_links_enabled? }
  end

  validates :markup, inclusion: { in: PostMarkup::FORMATS.keys }
  include PostEditing
  include PostReplies

  belongs_to :topic
  after_create { topic.touch }
  after_create { Alert.publish(self) }
  belongs_to :member
  has_many :post_thanks
  # Holding, restoring or moving a historical post does not rewrite it.
  validates :body, presence: true, length: { maximum: :body_limit },
    if: -> { new_record? || will_save_change_to_body? }
  validate :topic_open, on: :create

  before_destroy { PostRedirect.create!(post_id: id, topic_id: topic_id) }

  private

  def body_limit
    # A legacy post may already be longer than today's editor allows.
    validation_context == :photo_removal ? [10_000, body_in_database.to_s.length].max : 10_000
  end

  def topic_open
    errors.add(:base, "This topic is locked.") if topic&.locked?
  end
end
