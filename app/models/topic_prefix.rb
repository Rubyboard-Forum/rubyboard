class TopicPrefix < ApplicationRecord
  TONES = %w[blue green amber red grey].freeze
  LIMIT = 24
  belongs_to :forum
  has_many :topic_labels

  normalizes :name, with: ->(name) { name.strip }
  validates :name, presence: true, length: { maximum: 24 },
    format: { without: /[<>\[\][:cntrl:]\u2028\u2029]/ }, uniqueness: { scope: :forum_id, case_sensitive: false }
  validates :tone, inclusion: { in: TONES }
  validates :position, numericality: { only_integer: true, in: 0..999 }
  validate :within_limit, if: -> { !retired? && (new_record? || will_save_change_to_retired?) }

  scope :listed, -> { order(:position, :id) }
  scope :current, -> { where(retired: false) }

  def self.available(forum, access)
    list = current.where(forum: forum).listed
    access.moderator?(forum) ? list : list.where(staff_only: false)
  end

  def self.choice!(forum, id, access)
    return if id == "" || id.nil?
    if /\A[1-9]\d{0,17}\z/.match?(id.to_s)
      choice = available(forum, access).lock("FOR SHARE").find_by(id: id)
      return choice if choice
    end
    raise PostingPolicy::Blocked, I18n.t("prefixes.unavailable")
  end

  private

  def within_limit
    if forum && self.class.current.where(forum: forum).where.not(id: id).count >= LIMIT
      errors.add(:base, I18n.t("prefixes.limit", count: LIMIT))
    end
  end
end
