# Incomplete polls are valid drafts. Validate the final choices on publication.
class PollFields
  attr_reader :question, :options, :days

  def initialize(source)
    @question = source[:poll_question].to_s
    @options = source[:poll_options].to_s.gsub(/\r\n?/, "\n")
    @days = source[:poll_days].to_s
  end

  def present?
    question.present? || options.present? || days.present?
  end

  def draft_attributes
    { poll_question: question, poll_options: options, poll_days: days }
  end

  def validate_for_review!
    return unless present?
    poll = Poll.new(**attributes)
    poll.valid?
    poll.errors.delete(:member)
    poll.errors.delete(:topic)
    raise ActiveRecord::RecordInvalid, poll if poll.errors.any?
  end

  def publish!(topic, member)
    return unless present?
    Poll.create!(topic: topic, member: member, **attributes)
  end

  def matches?(topic)
    poll = Poll.find_by(topic: topic)
    return !present? unless poll
    attributes.all? { |key, value| poll[key] == value }
  end

  private

  def attributes
    duration = Poll::DURATIONS.find { |value| value.to_s == days } || 0 if days.present?
    { question: question.strip, options: options.lines.map(&:strip).reject(&:blank?), days: duration }
  end
end
