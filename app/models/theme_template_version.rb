class ThemeTemplateVersion < ApplicationRecord
  belongs_to :board_extension
  LIMIT = 10

  def self.record!(theme, part, source)
    versions = theme.template_versions.where(part: part)
    versions.create!(source: source)
    oldest = versions.order(id: :desc).offset(LIMIT - 1).pick(:id)
    versions.where("id < ?", oldest).delete_all if oldest
  end
end
