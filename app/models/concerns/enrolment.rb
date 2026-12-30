module Enrolment
  extend ActiveSupport::Concern

  included do
    generates_token_for :recovery, expires_in: 30.minutes do
      Digest::SHA256.hexdigest([email, password_digest, reset_nonce].join(":"))
    end

    before_save :clear_recovery, if: -> { suspended_at_changed? || suspended_until_changed? || password_digest_changed? || email_changed? }
  end

  class_methods do
    def registration_mode
      RegistrationSetting.current
    end

    def recoverable
      unsuspended.where(email_less_status: nil).where.not(email: nil).where.not(verified_at: nil).where.not(password_digest: nil)
    end

    def recovery_for(token)
      recoverable.where.not(reset_nonce: nil).find_by_token_for(:recovery, token.to_s)
    end
  end

  def issue_recovery_token!
    with_lock do
      return unless login_allowed? && verified? && email.present?
      update!(reset_nonce: SecureRandom.hex(16))
      generate_token_for(:recovery)
    end
  end

  private

  def clear_recovery
    self.reset_nonce = nil
  end
end
