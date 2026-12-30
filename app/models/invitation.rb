class Invitation < ApplicationRecord
  class RegistrationDisabled < StandardError; end

  belongs_to :inviter, class_name: "Member", optional: true

  scope :active, -> { where("expires_at > ?", Time.current) }
  scope :staff_issued, -> { where.not(inviter_id: nil) }

  validates :email, length: { maximum: 254 }, format: { with: URI::MailTo::EMAIL_REGEXP }

  def self.issue!(email, inviter: nil)
    token = SecureRandom.urlsafe_base64(32)
    invitation = transaction do
      # The form or controller may have read the policy before this transaction.
      uncached do
        mode = Member.registration_mode
        raise RegistrationDisabled unless mode == "open" || (mode == "invite" && inviter)
        raise RegistrationCount::Full if RegistrationCount.full?
      end

      where("expires_at <= ?", Time.current).delete_all
      previous = inviter ? staff_issued : where(inviter_id: nil)
      previous.where(email: email).delete_all
      create!(email: email, inviter: inviter, token_digest: Digest::SHA256.hexdigest(token),
              expires_at: inviter ? 7.days.from_now : 1.hour.from_now)
    end
    [invitation, token]
  end

  def self.for_token(token)
    return if token.blank? || !RegistrationSetting::MAIL_ENABLED.include?(Member.registration_mode)

    invitation = active.find_by(token_digest: Digest::SHA256.hexdigest(token.to_s))
    return unless invitation
    if invitation.inviter_id
      return unless invitation.inviter.staff? && !invitation.inviter.suspended?
    elsif Member.registration_mode != "open"
      return
    end
    invitation
  end

  def accept!(**attributes)
    transaction do
      member = RegistrationCount.register!(**attributes, email: email, verified_at: Time.current)
      Invitation.where(email: email).delete_all
      member
    end
  end
end
