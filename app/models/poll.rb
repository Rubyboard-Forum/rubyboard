class Poll < ApplicationRecord
  DURATIONS = [1, 3, 7, 14, 30].freeze
  belongs_to :topic
  belongs_to :member
  has_many :votes, class_name: "PollVote"
  has_many :historical_votes, class_name: "HistoricalPollVote"

  # A ballot records a one-based position. Labels and order must never change.
  attr_readonly :topic_id, :member_id, :question, :options, :days, :historical_counts, :historical_guest_voters, :historical_max_choices
  validates :question, presence: true, length: { maximum: 160 }, unless: :historical?
  validates :days, inclusion: { in: DURATIONS, message: "must match a listed voting period." }, allow_nil: true
  validate :valid_choices, unless: :historical?
  validate :valid_historical_poll, if: :historical?

  def historical? = has_attribute?(:historical_counts) && !historical_counts.nil?

  def results
    return votes.group(:choice).count unless historical?

    historical_counts.each_with_index.to_h { |count, index| [index + 1, count] }
  end

  def deadline
    created_at + (24 * days).hours if days
  end

  def choices_for(member)
    return [] unless member

    (historical? ? historical_votes : votes).where(member: member).pluck(:choice)
  end

  def closed?
    historical? || closed_at.present? || (days.present? && Time.current >= deadline)
  end

  def closable_by?(actor, access: ForumAccess.for(actor))
    return false unless actor && !closed?

    return access.owner? if topic.board_pin?

    access.moderator?(topic.forum_id) || (actor.id == member_id && access.allowed?(topic.forum_id, :edit))
  end

  private

  def valid_historical_poll
    unless HistoricalPollFormat.valid?(question, options, historical_counts) && closed_at.present? && days.nil? &&
        HistoricalPollFormat.valid_guest_voters?(historical_guest_voters, historical_counts) &&
        HistoricalPollFormat.valid_max_choices?(historical_max_choices, options)
      errors.add(:base, "Invalid historical poll, choices or totals")
    end
  end

  def valid_choices
    unless options.is_a?(Array) && options.size.between?(2, 10)
      return errors.add(:base, "Enter between 2 and 10 poll choices.")
    end
    unless options.all? { |option| option.is_a?(String) && option.present? && option.length <= 100 }
      return errors.add(:base, "Each poll choice must contain 1 to 100 characters.")
    end
    if options.map { |option| option.strip.downcase }.uniq.size != options.size
      errors.add(:base, "Poll choices must be distinct.")
    end
  end
end
