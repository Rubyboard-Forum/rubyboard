class ProfileField < ApplicationRecord
  MAX_FIELDS = 12
  AUDIENCES = %w[members public].freeze
  SINGLE_LINE = /[<>[:cntrl:]\u2028\u2029]/

  has_many :profile_values, dependent: :delete_all
  normalizes :name, :hint, with: ->(value) { value.strip }
  validates :name, presence: true, length: { maximum: 32 }, uniqueness: { case_sensitive: false }
  validates :hint, length: { maximum: 120 }
  validates :name, :hint, format: { without: SINGLE_LINE }
  validates :audience, inclusion: { in: AUDIENCES }
  validate :check_capacity, on: :create

  def choices
    audience == "public" ? %w[private members public] : %w[private members]
  end

  def configure!(changes)
    transaction do
      fields = ProfileField.order(:id).lock.to_a
      if persisted? && fields.find { |field| field.id == id }&.lock_version != lock_version
        raise ActiveRecord::StaleObjectError.new(self, "update")
      end
      assign_attributes(changes)

      # Retiring a post detail also retires opt-ins. Switching back later
      # should never publish someone's old answer beside their posts.
      if in_posts?
        previous = ProfileField.where(in_posts: true).where.not(id: id)
        ProfileValue.where(profile_field: previous, in_posts: true).update_all(in_posts: false)
        previous.update_all(in_posts: false)
      elsif persisted? && in_posts_in_database
        profile_values.where(in_posts: true).update_all(in_posts: false)
      end
      if persisted? && audience == "members" && audience_in_database == "public"
        profile_values.where(audience: "public").update_all(audience: "members")
      end
      save!
    end
  end

  private

  def check_capacity
    errors.add(:base, I18n.t("club_fields.limit", max: MAX_FIELDS)) if ProfileField.count >= MAX_FIELDS
  end
end
