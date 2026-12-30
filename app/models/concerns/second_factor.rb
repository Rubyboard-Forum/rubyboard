module SecondFactor
  extend ActiveSupport::Concern

  included do
    encrypts :otp_secret
  end

  def two_factor_enabled?
    otp_secret.present?
  end

  # Call under the same member lock as the password challenge and session creation.
  def enrol_second_factor(key, code)
    return if two_factor_enabled? || key.blank?

    timestamp = otp_timestamp(key, code)
    return unless timestamp

    replace_authenticator_recovery_codes!(timestamp, otp_secret: key)
  end

  def rotate_authenticator_recovery_codes!(password:, code:, login:)
    with_lock do
      unless staff? && login_allowed? && two_factor_enabled? &&
          sessions.active.lock.find_by(id: login.id, token_digest: login.token_digest)
        raise ForumWrite::Forbidden
      end
      next unless password.is_a?(String) && code.is_a?(String) && matches_password?(password)

      timestamp = otp_timestamp(otp_secret, code.strip)
      next unless timestamp

      replace_authenticator_recovery_codes!(timestamp)
    end
  end

  def consume_second_factor(code)
    return false unless two_factor_enabled?

    if (timestamp = otp_timestamp(otp_secret, code))
      update!(last_otp_at: timestamp)
    elsif code.delete("-").match?(/\A[0-9a-fA-F]{32}\z/)
      digest = recovery_digest(code)
      return false unless otp_recovery_digests.include?(digest)

      update!(otp_recovery_digests: otp_recovery_digests - [digest])
    else
      false
    end
  end

  # Operator-only recovery. A reset of a forgotten password alone never removes TOTP.
  def recover_staff_access!(new_password)
    with_lock do
      raise ArgumentError, "No eligible staff account." unless staff? && login_allowed? && two_factor_enabled?
      raise ArgumentError, "Choose a different password." if new_password.blank? || authenticate(new_password)

      update!(password: new_password, password_confirmation: new_password, reset_nonce: nil,
        otp_secret: nil, last_otp_at: nil, otp_recovery_digests: [], password_recovery_digests: [])
    end
  end

  private

  def replace_authenticator_recovery_codes!(timestamp, **attributes)
    codes = Array.new(8) { SecureRandom.hex(16).scan(/.{4}/).join("-") }
    update!(**attributes, last_otp_at: timestamp, otp_recovery_digests: codes.map { |code| recovery_digest(code) })
    codes
  end

  def otp_timestamp(key, code)
    return unless code.match?(/\A[0-9]{6}\z/)

    ROTP::TOTP.new(key).verify(code, drift_behind: 30, drift_ahead: 30, after: last_otp_at)
  end

  def recovery_digest(code)
    Digest::SHA256.hexdigest(code.delete("-").downcase)
  end
end
