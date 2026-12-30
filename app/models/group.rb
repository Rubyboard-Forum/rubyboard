class Group < ApplicationRecord
  # Foreign keys also cascade if a batch operation skips model callbacks.
  has_many :memberships, dependent: :delete_all
  has_many :members, through: :memberships
  has_many :forum_grants, dependent: :delete_all

  normalizes :name, with: ->(value) { value.strip }
  normalizes :badge, with: ->(value) { value.to_s.strip }, apply_to_nil: true
  normalizes :color, with: ->(value) { value.strip.downcase }
  validates :name, presence: true, length: { maximum: 48 }, uniqueness: { case_sensitive: false }
  validates :badge, length: { maximum: 24 }
  validates :name, :badge, format: { without: /[<>[:cntrl:]]/, message: "must be plain text" }
  validates :color, format: { with: /\A#[a-f0-9]{6}\z/, message: "must be a six-digit hex color" }

  after_destroy { ForumAccess.invalidate! }
  after_rollback { ForumAccess.invalidate! }
end
