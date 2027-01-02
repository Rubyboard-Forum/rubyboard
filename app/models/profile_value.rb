# These are answers members wrote here. Imports stay in ImportedProfileValue.
class ProfileValue < ApplicationRecord
  MAX_LENGTH = 72

  belongs_to :profile_field
  belongs_to :member
  encrypts :body
  normalizes :body, with: ->(value) { value.strip }
  validates :body, presence: true, length: { maximum: MAX_LENGTH }, format: { without: ProfileField::SINGLE_LINE }
  validate :audience_permitted

  scope :labelled, -> {
    joins(:profile_field).select("profile_values.*, profile_fields.name AS label").order(:profile_field_id)
  }
  scope :shared_with, ->(viewer) {
    if viewer&.login_allowed?
      labelled.where(audience: %w[members public])
    else
      labelled.where(audience: "public", profile_fields: { audience: "public" })
    end
  }

  def self.on_profile(member, viewer)
    return none if member.closed? || !table_exists?

    entries = member == viewer ? labelled : shared_with(viewer)
    entries.where(member: member)
  end

  def self.beside_posts(author_ids, viewer)
    return {} unless table_exists?

    shared_with(viewer).where(member_id: author_ids, in_posts: true, profile_fields: { in_posts: true })
      .index_by(&:member_id)
  end

  def self.download(member)
    return [] unless table_exists?

    labelled.where(member: member).map do |answer|
      { name: answer.label, value: answer.body, audience: answer.audience, in_posts: answer.in_posts? }
    end
  end

  private

  def audience_permitted
    return unless profile_field
    errors.add(:audience, :inclusion) unless profile_field.choices.include?(audience)
    errors.add(:in_posts, :invalid) if in_posts? && (!profile_field.in_posts? || audience == "private")
  end
end
