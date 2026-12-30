class BoardSetting < ApplicationRecord
  PAGE_SIZES = 1..100

  normalizes :name, :tagline, with: ->(value) { value.strip }
  normalizes :announcement, with: ->(value) { value.gsub(/\r\n?/, "\n").strip }
  normalizes :abuse_contact_email, with: ->(value) { value.strip }
  validates :abuse_contact_email, length: { maximum: 254 }, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validates :name, presence: true, length: { maximum: 48 }
  validates :tagline, length: { maximum: 80 }, exclusion: { in: [nil] }
  validates :name, :tagline, format: { without: /[<>[:cntrl:]\u2028\u2029]/, message: "must be a single line of plain text" }
  validates :announcement, length: { maximum: 1_000 }, exclusion: { in: [nil] },
    format: { without: /[[:cntrl:]&&[^\n\t]]/, message: "contains an invalid control character" }
  validate { errors.add(:time_zone, :inclusion) unless MemberClock.valid?(time_zone) }
  validates :links_per_post, numericality: { only_integer: true, in: 0..100 }
  validates :posts_per_minute, numericality: { only_integer: true, in: 1..100 }
  validates :topics_per_page, :posts_per_page, numericality: { only_integer: true, in: PAGE_SIZES }

  validate :ordered_maintenance_window, if: :maintenance_fields?

  before_create { self.id ||= 1 }

  # Show schema defaults on a fresh board without writing during a read.
  def self.current = find_or_initialize_by(id: 1)

  def revision = persisted? ? lock_version.to_s : "new"

  def self.public_index_available?
    (Rails.env.production? || Rails.env.test?) && column_names.include?("public_indexing")
  end

  def allow_public_index?
    self.class.public_index_available? && self[:public_indexing] == true
  end

  def post_thanks_enabled? = has_attribute?(:post_thanks_enabled) && self[:post_thanks_enabled] == true

  # Keep the stored switch independent from the effective state. Evaluate
  # the time on each check, even when reusing one instance across a boundary.
  def read_only? = self[:read_only] || maintenance_until.present?

  def maintenance_until
    return if self[:read_only] || !maintenance_fields?
    return unless maintenance_starts_at && maintenance_ends_at

    now = Time.current
    maintenance_ends_at.utc if maintenance_starts_at <= now && now < maintenance_ends_at
  end

  private

  def maintenance_fields? = has_attribute?(:maintenance_starts_at) && has_attribute?(:maintenance_ends_at)

  def ordered_maintenance_window
    return unless maintenance_starts_at || maintenance_ends_at

    if !maintenance_starts_at || !maintenance_ends_at
      errors.add(:base, "Enter both maintenance times or clear both fields.")
    elsif maintenance_ends_at <= maintenance_starts_at
      errors.add(:base, "The maintenance end must be later than the start.")
    end
  end
end
