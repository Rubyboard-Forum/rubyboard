class SpamSetting < ApplicationRecord
  MAX_RULES = 50
  DOMAIN = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/i
  RANGES = {
    signup_attempts: 0..100, new_member_days: 0..90, new_member_posts: 1..100,
    new_member_links: 0..100, new_contact_limit: 0..10, new_chat_limit: 0..12
  }.freeze

  RANGES.each do |field, range|
    validates field, numericality: { only_integer: true, in: range, minimum: range.min, maximum: range.max }
  end
  normalizes :domains, :email_domains, with: ->(value) { value.lines.map { |line| line.strip.downcase }.reject(&:empty?).uniq.join("\n") }
  normalizes :phrases, with: ->(value) { value.lines.map { |line| line.squish.downcase }.reject(&:empty?).uniq.join("\n") }
  validate :valid_rules

  def self.current = find_or_initialize_by(id: 1)

  def revision = persisted? ? lock_version.to_s : "new"
  def domain_rules = domains.to_s.split("\n")
  def email_domain_rules = email_domains.to_s.split("\n")
  def phrase_rules = phrases.to_s.split("\n")

  # Accounts age out automatically or graduate earlier with normal published
  # contributions. Reading, drafting and an ordinary first post need no test.
  def newcomer?(member)
    !member.staff? && newcomer_activity?(member.created_at) { member.posts.limit(new_member_posts).count }
  end

  # Ask for the post count only for accounts still in the age window.
  def newcomer_activity?(joined_at)
    enabled? && new_member_days.positive? && joined_at > new_member_days.days.ago && yield < new_member_posts
  end

  private

  def valid_rules
    { domains: domain_rules, email_domains: email_domain_rules }.each do |field, rules|
      if rules.length > MAX_RULES || rules.any? { |domain| domain.length > 253 || !DOMAIN.match?(domain) }
        errors.add(field, :invalid_domains, limit: MAX_RULES)
      end
    end
    if phrase_rules.length > MAX_RULES || phrase_rules.any? { |phrase| !(4..120).cover?(phrase.length) }
      errors.add(:phrases, :invalid_phrases, limit: MAX_RULES)
    end
  end
end
