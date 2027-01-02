class SpamActivity < ApplicationRecord
  self.primary_key = nil
  WINDOW = 30
  LABELS = {
    "honeypot" => "Automated signup field", "signup_rate" => "Signup throttle",
    "reserved_name" => "Reserved member name", "word_rule" => "Matched a forum word rule",
    "email_domain" => "Matched a signup email domain",
    "domain" => "Matched a domain rule", "phrase" => "Matched a phrase rule",
    "links" => "New member link limit", "repeat" => "Repeated submission",
    "contacts" => "New conversation limit", "chat_rate" => "New member chat throttle"
  }.freeze
  SURFACES = {
    "profile_name" => "Name change blocked", "profile_answer" => "Profile answer blocked",
    "registration" => "Signup blocked", "post_review" => "Post sent for review",
    "post_edit" => "Edit blocked", "image_post" => "Photo post needs review",
    "message" => "Private message blocked", "chat" => "Chat line blocked", "profile" => "Signature blocked"
  }.freeze

  def self.recent
    where(day: (Time.now.utc.to_date - (WINDOW - 1))..)
  end

  # Aggregate only. No submitted text, users, addresses or IPs go into this table.
  def self.record!(surface, signal)
    day = Time.now.utc.to_date
    upsert_all([{ day: day, surface: surface, signal: signal, total: 1 }],
      unique_by: :spam_activity_by_day, on_duplicate: Arel.sql("total = spam_activities.total + 1"))
    where(day: ...day.advance(days: 1 - WINDOW)).delete_all
  end
end
