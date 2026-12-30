class MessageReport < ApplicationRecord
  class NoReviewer < PostingPolicy::Blocked; end

  RETENTION = 90.days
  EXPIRY_NOTICE = 7.days
  OUTCOMES = { "handled" => "Handled", "dismissed" => "Dismissed" }.freeze

  belongs_to :author, class_name: "Member"
  belongs_to :reporter, class_name: "Member"
  belongs_to :reviewer, class_name: "Member", optional: true
  encrypts :body
  validates :category, inclusion: { in: Report::CATEGORIES.keys }
  validates :outcome, inclusion: { in: OUTCOMES.keys }, allow_nil: true

  scope :available, -> { where("created_at > ?", Time.current.utc - RETENTION) }
  scope :expiring, -> { available.where(created_at: ..(Time.current.utc - (RETENTION - EXPIRY_NOTICE))) }
  scope :reviewable_by, ->(member) {
    if member&.staff? && member.login_allowed?
      available.where.not(author: member).where.not(reporter: member)
        .where.not(id: MessageReportConflict.where(member: member).select(:message_report_id))
    else
      none
    end
  }

  # Reports refer to a particular received copy. A second recipient can
  # report independently without learning about an existing complaint.
  def self.source_for(reporter, message_id, imported_recipient_id: nil)
    if imported_recipient_id.present?
      raise ActiveRecord::RecordNotFound if message_id.present?
      delivery = ImportedRecipient.received_by(reporter).find(imported_recipient_id)
      message = delivery.imported_message
      raise ActiveRecord::RecordNotFound if message.sender_id == reporter.id
      [message, { imported_recipient_id: delivery.id }, message.recipients.pluck(:member_id)]
    else
      message = PrivateMessage.received_by(reporter).find(message_id)
      [message, { private_message_id: message.id }, []]
    end
  end

  def self.submit!(actor, message_id, category, imported_recipient_id: nil)
    uncached do
      transaction do
        reporter = Member.lock.find(actor.id)
        message, reference, participants = source_for(reporter, message_id, imported_recipient_id: imported_recipient_id)
        if exists?(reference)
          raise PostingPolicy::Blocked, I18n.t("private_account_flow.report.already_reported")
        end
        unless independent_reviewer?(reporter, message.sender)
          raise NoReviewer, I18n.t("private_account_flow.report.no_reviewer")
        end
        report = create!(reporter: reporter, author_id: message.sender_id, **reference,
          sent_at: message.created_at, category: category, body: message.body)
        (participants - [reporter.id, message.sender_id]).each_slice(250) do |members|
          MessageReportConflict.insert_all!(members.map { |id| { message_report_id: report.id, member_id: id } })
        end
        report
      end
    end
  rescue ActiveRecord::RecordNotUnique
    raise PostingPolicy::Blocked, I18n.t("private_account_flow.report.already_reported")
  end

  # Use only the two identities already known to the reporter here. If
  # this check depended on hidden recipients, the form could reveal BCCs.
  # Only reviewable_by can decide whether a particular owner may review.
  def self.independent_reviewer?(reporter, author)
    Member.unsuspended.where(role: "owner").where.not(id: [reporter.id, author.id])
      .where.not(password_digest: nil).directory.any?(&:login_allowed?)
  end

  def expires_at = created_at.utc + RETENTION
  def expiring? = expires_at <= EXPIRY_NOTICE.from_now

  def self.resolve!(actor, id, outcome)
    uncached do
      transaction do
        reviewer = Member.lock.find(actor.id)
        report = reviewable_by(reviewer).lock.find(id)
        raise PostingPolicy::Blocked, I18n.t("private_account_flow.report.already_reviewed") if report.resolved_at?
        report.update!(reviewer: reviewer, outcome: outcome, resolved_at: Time.current)
      end
    end
  end
end
