class Rank < ApplicationRecord
  MAX_POSTS = 1_000_000

  has_many :members, dependent: :nullify
  scope :special, -> { where(minimum_posts: nil) }
  scope :automatic, -> { where.not(minimum_posts: nil) }

  normalizes :name, with: ->(name) { name.strip }
  validates :name, presence: true, length: { maximum: 32 }, uniqueness: { case_sensitive: false },
    format: { without: /[<>[:cntrl:]]/, message: :plain_text }
  validates :minimum_posts, allow_nil: true, uniqueness: true,
    numericality: { only_integer: true, in: 0..MAX_POSTS }
  validate :no_assignees_on_conversion, on: :update

  def special? = minimum_posts.nil?

  # Load the ladder once per rendered page. A stored automatic rank would
  # disclose posts from forums the current reader cannot see.
  class Ladder
    def initialize
      special, @automatic = Rank.order(minimum_posts: :desc).partition(&:special?)
      @special = special.index_by(&:id)
    end

    def for(member, visible_posts:)
      @special[member.rank_id] || @automatic.bsearch { |rank| rank.minimum_posts <= visible_posts }
    end
  end

  private

  def no_assignees_on_conversion
    return unless will_save_change_to_minimum_posts? && !special? && members.exists?

    errors.add(:base, :assigned_conversion)
  end
end
