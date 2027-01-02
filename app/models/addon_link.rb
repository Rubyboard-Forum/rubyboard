# A named switch on a forum, or a reference from a topic to one of its
# replies. These are local to the original audience, even with code disabled.
class AddonLink < ApplicationRecord
  belongs_to :board_extension
  belongs_to :forum
  belongs_to :topic, optional: true
  belongs_to :post, optional: true
  validates :name, format: { with: Rubyboard::Addons::SLUG }
  validate :same_discussion

  private

  def same_discussion
    errors.add(:topic, :invalid) if topic_id && topic&.forum_id != forum_id
    errors.add(:post, :invalid) if post_id && (!topic_id || post&.topic_id != topic_id || post.removed?)
    errors.add(:board_extension, :invalid) unless board_extension&.server_addon&.plugin?
  end
end
