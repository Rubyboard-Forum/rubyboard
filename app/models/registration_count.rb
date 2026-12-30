class RegistrationCount < ApplicationRecord
  self.primary_key = "day"
  class Full < StandardError; end

  def self.used
    return 0 unless RegistrationSetting.tracks_signups?

    where(day: Time.now.utc.to_date).pick(:registrations).to_i
  end

  def self.full?
    limit = RegistrationSetting.daily_limit
    limit.positive? && used >= limit
  end

  # Count successful signups even while unlimited, so an owner can set or
  # tighten today's limit without losing earlier signups. Deleting a pending
  # member later must not release a slot.
  def self.register!(**attributes)
    SpamProtection.check_name!(attributes.fetch(:name))
    return Member.create!(**attributes) unless RegistrationSetting.tracks_signups?

    transaction(requires_new: true) do
      limit = uncached { RegistrationSetting.daily_limit }
      now = Time.now.utc
      day = now.to_date
      insert_all([{ day: day, registrations: 0 }], unique_by: :day)
      slots = where(day: day)
      slots = slots.where("registrations < ?", limit) if limit.positive?
      raise Full unless slots.update_all("registrations = registrations + 1") == 1

      Member.create!(**attributes, created_at: now)
    end
  end
end
