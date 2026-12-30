class Session < ApplicationRecord
  belongs_to :member
  scope :active, -> { where("created_at > ?", 30.days.ago) }

  def self.lookup(token, activity: true)
    return if token.blank?
    login = active.includes(:member).find_by(token_digest: Digest::SHA256.hexdigest(token))
    return unless login&.member&.login_allowed?
    interval = login.member.show_online? ? 1.minute : 5.minutes
    login.update_column(:last_seen_at, Time.current) if activity && login.last_seen_at < interval.ago
    login
  end

  def device
    browser = user_agent[/Firefox|Edg|Chrome|Safari|Opera/i] || "Browser"
    system = user_agent[/Android|iPhone|iPad|Windows|Macintosh|Linux/i]
    [browser == "Edg" ? "Edge" : browser, system].compact.join(" on ")
  end
end
