class InvitationCode < ApplicationRecord
  class Invalid < StandardError; end
  class LimitReached < StandardError; end
  class InvalidBatch < StandardError; end

  # No 0/O or 1/I. Leave the dashes out when typing if you prefer.
  ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ".freeze
  LIFETIMES = [1, 7, 14, 30].freeze
  MAX_BATCH = 20
  MAX_ACTIVE = 200

  belongs_to :inviter, class_name: "Member"
  scope :active, -> { where("expires_at > ?", Time.current) }

  def self.issue!(inviter:, count:, days:)
    unless count.is_a?(Integer) && days.is_a?(Integer) && (1..MAX_BATCH).cover?(count) && LIFETIMES.include?(days)
      raise InvalidBatch
    end

    transaction do
      RegistrationSetting.lock.find_by(id: 1)
      raise Invitation::RegistrationDisabled unless RegistrationSetting.code_only?
      owner = Member.lock.find(inviter.id)
      raise ForumWrite::Forbidden unless owner.staff? && owner.login_allowed?
      raise RegistrationCount::Full if RegistrationCount.full?

      where("expires_at <= ?", Time.current).delete_all
      raise LimitReached if active.count + count > MAX_ACTIVE

      expiry = days.days.from_now
      Array.new(count) do
        token = Array.new(20) { ALPHABET[SecureRandom.random_number(ALPHABET.length)] }.join
        ticket = create!(inviter: owner, expires_at: expiry, code_digest: digest(token))
        [ticket, token.scan(/.{5}/).join("-")]
      end
    end
  end

  # The signup transaction rolls the deletion back on a full board, name
  # collision, failed password check or changed application question.
  def self.consume!(value)
    code = digest(value)
    raise Invalid unless code
    raise Invalid unless RegistrationSetting.code_only?

    ticket = active.lock.find_by(code_digest: code)
    raise Invalid unless ticket

    owner = Member.lock.find_by(id: ticket.inviter_id)
    raise Invalid unless owner&.staff? && owner.login_allowed?
    raise Invalid unless active.where(id: ticket.id).delete_all == 1
  end

  def self.digest(value)
    return unless value.is_a?(String) && value.ascii_only? && value.bytesize <= 40

    plain = value.delete(" -").upcase
    return unless plain.match?(/\A[#{ALPHABET}]{20}\z/)

    Digest::SHA256.hexdigest(plain)
  end
  private_class_method :digest
end
