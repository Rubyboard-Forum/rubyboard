class Member < ApplicationRecord
  include Enrolment
  include PasswordRecoveryCodes
  include ReadingPreferences
  include SecondFactor

  AVATARS = %w[fox brown gold blue red green].freeze
  has_secure_password validations: false, reset_token: false
  belongs_to :rank, optional: true
  has_many :sessions, dependent: :delete_all
  has_many :posts
  has_many :read_marks
  has_many :sanctions
  has_many :memberships, dependent: :delete_all
  has_many :groups, through: :memberships
  after_save { ForumAccess.invalidate! if credentials_changed? }
  after_destroy { ForumAccess.invalidate! }
  after_rollback { ForumAccess.invalidate! }

  scope :unsuspended, -> { where("members.suspended_at IS NULL OR members.suspended_until <= ?", Time.current) }
  scope :restricted, -> {
    where.not(suspended_at: nil).where("members.suspended_until IS NULL OR members.suspended_until > ?", Time.current)
  }
  scope :directory, -> {
    where.not(verified_at: nil).or(where(email_less_status: "active"))
      .or(where(email: nil, password_digest: nil, email_less_status: nil))
      .where.not(id: ImportReference.where(kind: "author").select(:local_id)).where(closed_at: nil)
  }
  scope :attributed, -> { where(id: Member.directory.select(:id)).or(where.not(closed_at: nil)) }
  scope :with_name_containing, ->(name) {
    where("LOWER(members.name) LIKE ? ESCAPE '!'", "%#{sanitize_sql_like(name.downcase, '!')}%")
  }
  scope :pending_registration, -> {
    where(email_less_status: "pending", email: nil, verified_at: nil, suspended_at: nil, role: "member")
      .where.not(password_digest: nil)
  }

  def self.find_by_login(value)
    identifier = value.to_s.strip.downcase
    return if identifier.blank? || identifier.length > 254

    identifier.include?("@") ? find_by(email: identifier) : find_by("LOWER(name) = ?", identifier)
  end

  normalizes :email, with: ->(email) { email.strip.downcase }
  normalizes :name, with: ->(name) { name.strip }
  validates :name, length: { in: 2..24 }, format: { with: /\A[a-zA-Z0-9][a-zA-Z0-9_.-]*\z/ },
    uniqueness: { case_sensitive: false }
  validates :avatar, inclusion: { in: AVATARS }
  validates :role, inclusion: { in: %w[member owner] }
  validate { errors.add(:time_zone, :inclusion) unless MemberClock.valid?(time_zone) }
  validates :signature, length: { maximum: 160 }
  validates :email_less_status, inclusion: { in: %w[pending active] }, allow_nil: true
  validates :email, :verified_at, absence: true, if: :email_less_status?
  validates :email, presence: true, uniqueness: { case_sensitive: false }, length: { maximum: 254 },
    format: { with: URI::MailTo::EMAIL_REGEXP }, if: -> { account? && !email_less_status? }
  validate -> { errors.add(:password, :blank) unless password_digest.present? || @password_error }, if: :account?
  validates :password, length: { minimum: 12 }, confirmation: true, if: -> { password.present? }
  validate :password_format
  validate :closed_account_state
  validate :special_rank_only, if: :will_save_change_to_rank_id?
  # Existing operator tools set only suspended_at. A new legacy suspension
  # must not accidentally reuse the end time of an expired one.
  before_validation do
    if will_save_change_to_suspended_at? && (!suspended_at || !will_save_change_to_suspended_until?)
      self.suspended_until = nil
    end
  end
  after_update :revoke_sessions!, if: :credentials_changed?

  # BCrypt rejects NUL and truncates long input. Reject both before hashing.
  def password=(value)
    @password_error = if value.to_s.include?("\0")
      I18n.t("account_flow.password.null")
    elsif value.to_s.bytesize > 72
      I18n.t("account_flow.password.bytes")
    elsif !value.nil? && value.blank?
      I18n.t("account_flow.password.blank")
    end
    super(@password_error ? nil : value)
  end

  def closed? = has_attribute?(:closed_at) && closed_at.present?
  def verified? = verified_at.present?
  def suspended? = suspended_at.present? && (suspended_until.nil? || suspended_until.future?)
  def staff? = role == "owner"

  def matches_password?(value)
    value.present? && value.bytesize <= 72 && !value.include?("\0") && !!authenticate(value)
  end

  # The local demo seeds authors without a sign-in. A demo inbox never
  # grants account access and cannot send a reply.
  def demo_inbox?
    Rails.env.development? && persisted? && !account? && !suspended? && !closed?
  end

  def needs_first_post_review?(settings)
    settings.review_first_post? && !staff? && !posts.exists?
  end

  # A pre-upgrade schema or partial row gives no permission to deliver.
  def receive_private_messages?
    has_attribute?(:receive_private_messages) && self[:receive_private_messages] == true
  end

  def accepts_private_messages?
    receive_private_messages? && (login_allowed? || demo_inbox?)
  end

  def login_allowed?
    return false if closed? || suspended? || password_digest.blank?
    email_less_status? ? email_less_status == "active" : verified? && email.present?
  end

  def revoke_sessions!
    sessions.delete_all
    update_column(:pending_challenge_digest, nil) if pending_challenge_digest?
  end

  def mark_read(topic, post_id)
    ReadMark.advance(self, topic.id => post_id) if post_id
  end

  private

  def closed_account_state
    return unless has_attribute?(:closed_at)
    if closed_at_in_database && will_save_change_to_closed_at?
      errors.add(:base, "A closed account cannot be reopened.")
    end
    return unless closed?

    if name_in_database.present? && will_save_change_to_name?
      errors.add(:name, "must stay reserved for the closed account.")
    end
    if account? || signature? || avatar_version? || rank_id? || otp_secret? || last_otp_at? || reset_nonce? || pending_challenge_digest? ||
        password_recovery_digests.any? || otp_recovery_digests.any? || show_online?
      errors.add(:base, "A closed account cannot have sign-in credentials or a personal profile.")
    end
  end

  def special_rank_only
    errors.add(:rank, "must be a special rank") if rank_id && !Rank.special.exists?(rank_id)
  end

  def account?
    email_less_status? || email.present? || verified? || staff? || password_digest.present?
  end

  def password_format
    errors.add(:password, @password_error) if @password_error
  end

  def credentials_changed?
    saved_change_to_password_digest? || saved_change_to_suspended_at? || saved_change_to_suspended_until? ||
      saved_change_to_verified_at? ||
      saved_change_to_email? || saved_change_to_role? || saved_change_to_email_less_status? ||
      (has_attribute?(:closed_at) && saved_change_to_closed_at?)
  end
end
