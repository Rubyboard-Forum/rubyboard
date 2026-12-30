class Category < ApplicationRecord
  include BoardOrder
  ICONS = %w[auto chat tools star computer music gem none].freeze
  validates :icon, inclusion: { in: ICONS }

  def symbol
    icon == "auto" ? ICONS[1 + (id - 1) % 6] : icon
  end
  has_many :forums, -> { in_board_order }

  normalizes :name, with: ->(name) { name.strip }
  validates :name, presence: true, length: { maximum: :name_limit }

  private

  def board_siblings = self.class.all
end
