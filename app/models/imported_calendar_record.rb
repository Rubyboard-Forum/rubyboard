class ImportedCalendarRecord < ApplicationRecord
  # Native member, group and topic IDs are private evidence. There are no
  # local associations, permission grants, reminders or event rendering.
  include ImportedCatalogRecord

  def self.catalog_name = "calendar"
  def self.record_validator = BoardMove::CalendarRecord
end
