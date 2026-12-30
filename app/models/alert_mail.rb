# One cursor per opted-in recipient. A delivery never copies post text into a queue.
class AlertMail < ApplicationRecord
  belongs_to :member

  OPTIONS = { "Off" => "off", "At most once an hour" => "hourly", "Daily digest" => "daily" }.freeze
  generates_token_for(:unsubscribe) { nonce }

  def self.eligible?(member)
    ActionMailer::Base.perform_deliveries && member&.login_allowed? && member.verified? && member.email.present?
  end

  def self.for(member)
    find_by(member: member, address_digest: Digest::SHA256.hexdigest(member.email))
  end

  def self.configure(member, frequency)
    return false unless OPTIONS.value?(frequency)

    member.with_lock do
      return false unless eligible?(member)
      preference = find_or_initialize_by(member: member)
      return false if preference.bounced_at? && preference.address_matches?
      preference.bounced_at = nil
      return true if preference.persisted? && preference.frequency == frequency && preference.address_matches?

      preference.reset_delivery(frequency)
    end
  end

  # Only an operator may clear a confirmed hard bounce. Consent stays off.
  def self.suppress!(address, bounced: true)
    member = Member.find_by!(email: address)
    member.with_lock do
      raise ActiveRecord::RecordNotFound unless member.email == address.strip.downcase
      preference = find_or_initialize_by(member: member)
      preference.bounced_at = bounced ? Time.current : nil
      preference.reset_delivery("off")
    end
  end

  def self.unsubscribe(token)
    transaction do
      preference = lock.find_by_token_for(:unsubscribe, token.to_s)
      preference&.reset_delivery("off")
    end
  end

  def address_matches?
    address_digest == Digest::SHA256.hexdigest(member.email.to_s)
  end

  def reset_delivery(value)
    self.class.transaction do
      TableLock.with_retry { Alert.lock_mail_cursor! } unless value == "off"
      update!(frequency: value, address_digest: Digest::SHA256.hexdigest(member.email.to_s),
        nonce: SecureRandom.hex(16), due_at: (next_due(value) unless value == "off"),
        through_id: Alert.where(member_id: member_id).maximum(:id).to_i,
        failures: 0, batch_end: nil, lease: nil)
    end
  end

  def next_due(value = frequency)
    value == "daily" ? 24.hours.from_now : 1.hour.from_now
  end
end
