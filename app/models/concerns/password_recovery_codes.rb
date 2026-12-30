module PasswordRecoveryCodes
  extend ActiveSupport::Concern

  CODE_COUNT = 8

  # These codes reset a password. They never satisfy an owner's second factor.
  def issue_password_recovery_codes!
    with_lock do
      unless !closed? && !suspended? && password_digest? && (login_allowed? || email_less_status == "pending")
        raise ForumWrite::Forbidden
      end
      codes = Array.new(CODE_COUNT) { "rb-#{SecureRandom.hex(16).scan(/.{4}/).join('-')}" }
      update!(password_recovery_digests: codes.map { |code| password_code_digest(code) })
      codes
    end
  end

  # Check and consume under the member lock. Invalid password changes leave the
  # code available. A concurrent reset can consume a given code only once.
  def reset_password_with_code!(code, password:, confirmation:)
    with_lock do
      return false unless login_allowed?
      digest = password_code_digest(code)
      return false unless digest && password_recovery_digests.any? { |stored| ActiveSupport::SecurityUtils.secure_compare(stored, digest) }

      update!(password: password, password_confirmation: confirmation,
        password_recovery_digests: password_recovery_digests - [digest])
      true
    end
  end

  private

  def password_code_digest(code)
    normalized = code.to_s.strip.downcase.delete("-")
    Digest::SHA256.hexdigest(normalized) if normalized.match?(/\Arb[0-9a-f]{32}\z/)
  end
end
