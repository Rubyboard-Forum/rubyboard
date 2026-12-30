class RegistrationAnswer < ApplicationRecord
  class ChangedQuestion < StandardError; end

  MAX_LENGTH = 500
  belongs_to :member
  encrypts :body

  normalizes :body, with: ->(text) { text.gsub(/\r\n?/, "\n").strip }
  validates :question, presence: true
  validates :body, presence: true, length: { maximum: MAX_LENGTH },
    format: { without: /[\x00-\x08\x0B-\x1F\x7F]/ }

  # Save the wording the applicant saw. Never pair an old reply with a new prompt.
  def self.for_signup(mode:, revision:, answer:)
    question = RegistrationSetting.question_for(mode)
    return if question.blank? && revision.blank?

    raise ChangedQuestion unless question.present? && revision == revision_for(question)
    new(question: question, body: answer.is_a?(String) ? answer : nil)
  end

  def self.revision_for(question)
    Digest::SHA256.hexdigest(question)
  end
end
