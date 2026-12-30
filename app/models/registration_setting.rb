class RegistrationSetting < ApplicationRecord
  MODES = {
    "open" => "Verify by email",
    "automatic" => "No email · Activate immediately",
    "approval" => "No email · Admin approval",
    "invite" => "Invitation only",
    "closed" => "Closed"
  }.freeze
  EMAIL_LESS = %w[automatic approval].freeze
  MAIL_ENABLED = %w[open invite].freeze

  MAX_QUESTION_LENGTH = 160
  MAX_DAILY_LIMIT = 2_147_483_647

  validates :mode, inclusion: { in: MODES.keys }
  validates :daily_limit, numericality: { only_integer: true, in: 0..MAX_DAILY_LIMIT },
    if: -> { has_attribute?(:daily_limit) }

  validates :approval_question, length: { maximum: MAX_QUESTION_LENGTH },
    format: { without: /[[:cntrl:]]/ }, if: -> { has_attribute?(:approval_question) }

  def self.available
    if Rails.env.production? && !ActionMailer::Base.perform_deliveries
      MODES.except(*MAIL_ENABLED)
    else
      MODES
    end
  end

  def self.managed?
    ENV.key?("RUBYBOARD_REGISTRATION")
  end

  def self.current
    mode = ENV.fetch("RUBYBOARD_REGISTRATION") do
      where(id: 1).pick(:mode) || (Rails.env.production? ? "closed" : "open")
    end
    available.key?(mode) ? mode : "closed"
  end

  def self.tracks_signups?
    column_names.include?("daily_limit")
  end

  def self.daily_limit
    tracks_signups? ? where(id: 1).pick(:daily_limit).to_i : 0
  end

  def self.supports_questions?
    column_names.include?("approval_question")
  end

  def self.approval_question
    supports_questions? ? where(id: 1).pick(:approval_question).to_s : ""
  end

  def self.question_for(mode)
    approval_question.presence if mode == "approval"
  end

  def self.configure!(mode, daily_limit: :unchanged, approval_question: :unchanged)
    raise ArgumentError, "Registration is managed by RUBYBOARD_REGISTRATION." if managed?
    raise ArgumentError, "Unknown registration mode." unless available.key?(mode)

    transaction do
      policy = lock.find_or_initialize_by(id: 1)
      policy.daily_limit = daily_limit unless daily_limit == :unchanged
      policy.approval_question = approval_question.strip unless approval_question == :unchanged
      policy.update!(mode: mode)
      # A retired link must not become usable again after another policy change.
      if mode == "invite"
        Invitation.where(inviter_id: nil).delete_all
      elsif !MAIL_ENABLED.include?(mode)
        Invitation.delete_all
      end
    end
  end
end
