class Report < ApplicationRecord
  class Conflict < StandardError; end
  class ChangedReason < Conflict; end

  CATEGORIES = { "spam" => "Spam", "harassment" => "Harassment", "unsafe" => "Unsafe content",
    "privacy" => "Privacy concern", "other" => "Other" }.freeze

  belongs_to :forum
  belongs_to :reporter, class_name: "Member"
  belongs_to :author, class_name: "Member"
  belongs_to :assignee, class_name: "Member", optional: true
  has_one :evidence, -> { available }, class_name: "ReportEvidence"
  has_one :resolution, class_name: "ReportResolution"
  has_one :appeal, class_name: "ReportAppeal"
  has_many :events, class_name: "ReportEvent"
  has_one :historical_reopening, class_name: "HistoricalReportReopening"

  encrypts :details
  attr_readonly :reason_label, :reason_requires_details
  validates :category, inclusion: { in: CATEGORIES.keys }
  validates :details, length: { maximum: 2000 }
  validates :details, presence: true, if: -> { category == "other" && reason_label.nil? }
  validates :details, length: { minimum: 3, too_short: :reason_minimum }, if: :reason_requires_details?

  scope :reported_by, ->(member) { where(reporter: member, forum_id: Forum.visible_to(member).select(:id)) }
  scope :warnings_for, ->(member) {
    joins(:resolution).where(author: member, forum_id: Forum.visible_to(member).select(:id),
      report_resolutions: { disposition: "warning" })
  }
  scope :unread_warnings_for, ->(member) { warnings_for(member).where(warning_read_at: nil) }
  scope :reviewable_by, ->(member) {
    where(forum_id: ForumAccess.for(member).ids_for(:moderate)).where.not(author: member).where.not(reporter: member)
  }
  scope :pending_appeals, -> { joins(:appeal).where(report_appeals: { reviewed_at: nil }) }

  def self.actionable_reports_for(member, forum_id: nil)
    reports = reviewable_by(member).where(resolved_at: nil)
    reports = reports.where(forum_id: forum_id) if forum_id
    actionable_assignments(reports, member)
  end

  def self.actionable_appeals_for(member, forum_id: nil)
    appeals = reviewable_by(member).pending_appeals.joins(:resolution)
      .where.not(report_resolutions: { resolver_id: member.id })
    appeals = appeals.where(forum_id: forum_id) if forum_id
    actionable_assignments(appeals, member)
  end

  def self.actionable_assignments(cases, member)
    return cases if ForumAccess.for(member).owner?

    # Match claimable?: a moderator can reclaim a case when the assignee
    # loses moderation rights in that particular forum. Order by assignee
    # so the permission snapshot is reused while reviewing their cases.
    assigned = cases.where.not(assignee_id: [nil, member.id]).select(:id, :forum_id, :assignee_id)
    busy = assigned.preload(:assignee).find_each(batch_size: 250, cursor: %i[assignee_id id]).filter_map do |report|
      report.id if ForumAccess.for(report.assignee).moderator?(report.forum_id)
    end
    cases.where.not(id: busy)
  end
  private_class_method :actionable_assignments

  def self.submit!(actor, post_id, category:, details:, revision:)
    uncached do
      transaction do
        post = Post.visible_to(actor).lock.find(post_id)
        topic = post.topic
        ForumWrite.check!(actor, topic.forum_id, :read)
        raise ForumWrite::Forbidden if actor.id == post.member_id
        raise Conflict, I18n.t("moderation_case.conflicts.changed_post") if revision.to_s != post.revision_number.to_s

        report = new(post_id: post.id, author_id: post.member_id, reporter: actor, forum_id: topic.forum_id,
          category: category, details: details)
        if category.to_s.start_with?("reason:")
          # A label, requirement or availability change invalidates open forms.
          match = /\Areason:([1-9]\d{0,18}):\d{1,19}\z/.match(category)
          choice = ReportReason.available.lock.find_by(id: match[1]) if match
          raise ChangedReason, I18n.t("custom_post_reasons.changed") unless choice && choice.selector == category

          report.assign_attributes(category: "other", reason_label: choice.label, reason_requires_details: choice.require_details,
            details: details.to_s.gsub(/\A[[:space:]]+|[[:space:]]+\z/, ""))
        end
        report.save!
        report.create_evidence!(body: post.body, title: topic.title, revision: post.revision_number,
          expires_at: ReportEvidence::RETENTION.from_now)
        report
      end
    end
  rescue ActiveRecord::RecordNotUnique
    raise Conflict, I18n.t("moderation_case.conflicts.existing_report")
  end

  def reason_name
    return I18n.t("historical_reports.live_reason") if historical_reopening
    reason_label || I18n.t("ui.report_categories.#{category}")
  end
  def pending_appeal? = appeal&.pending? == true
  def closed? = resolved_at? && !pending_appeal?

  def eligible?(actor)
    ![reporter_id, author_id].include?(actor.id) && !(pending_appeal? && actor.id == resolution.resolver_id)
  end

  def claimable?(actor)
    return false if closed? || !eligible?(actor) || assignee_id == actor.id
    !assignee_id || actor.staff? || !ForumAccess.new(assignee).moderator?(forum_id)
  end

  def claim!(actor)
    moderate(actor, :claim) do |member|
      raise Conflict, I18n.t("moderation_case.conflicts.claimed") unless claimable?(member)
      update!(assignee: member)
    end
  end

  def release!(actor)
    moderate(actor, :release) { update!(assignee: nil) }
  end

  def add_note!(actor, note)
    moderate(actor, :note, note: note)
  end

  # A warning is addressed to the author in the original forum. The
  # reporter and reviewer remain independent even if the discussion moved.
  def warning_allowed?(actor, access: ForumAccess.for(actor), recipient: author)
    return false unless eligible?(actor) && PostWarning.recipient_allowed?(recipient, forum, access: access)

    # A moved or deleted post can leave only historical evidence. Check a
    # board-wide pin only when the post remains in the original forum.
    access.owner? || !Post.with_removed.joins(:topic)
      .where(id: post_id, topics: { forum_id: forum_id, board_pin: true }).exists?
  end

  def resolve!(actor, disposition:, reason:)
    moderate(actor, :resolve) do |member, access|
      raise Conflict, I18n.t("moderation_case.conflicts.report_closed") if resolved_at?
      if disposition == "warning" && !warning_allowed?(member, access: access, recipient: Member.lock.find(author_id))
        raise Conflict, I18n.t("moderation_case.warning_unavailable")
      end
      create_resolution!(resolver: member, disposition: disposition, reason: reason)
      update!(resolved_at: Time.current, assignee: nil)
    end
  end

  def review!(actor, outcome:, reason:)
    moderate(actor, :review) do |member|
      raise Conflict, I18n.t("moderation_case.conflicts.no_appeal") unless pending_appeal?
      appeal.update!(reviewer: member, outcome: outcome, review_reason: reason, reviewed_at: Time.current)
      update!(assignee: nil, warning_read_at: nil)
    end
  end

  def appeal_warning!(actor, statement)
    with_warning(actor) do
      raise Conflict, I18n.t("moderation_case.conflicts.existing_appeal") if appeal
      create_appeal!(statement: statement)
      update!(warning_read_at: Time.current)
    end
  end

  def read_warning!(actor)
    with_warning(actor) { update!(warning_read_at: Time.current) }
  end

  private

  def with_warning(actor)
    self.class.uncached do
      with_lock do
        ForumWrite.check!(actor, forum_id, :read)
        raise ActiveRecord::RecordNotFound unless actor.id == author_id && resolution&.warning?
        yield
      end
    end
  end

  def moderate(actor, action, note: nil)
    self.class.uncached do
      with_lock do
        access = ForumWrite.check!(actor, forum_id, :moderate)
        raise ForumWrite::Forbidden unless eligible?(actor)
        raise Conflict, I18n.t("moderation_case.conflicts.case_closed") if closed?
        raise Conflict, I18n.t("moderation_case.conflicts.claim_required") if action != :claim && assignee_id != actor.id

        member = Member.find(actor.id)
        yield member, access if block_given?
        events.create!(actor: member, kind: action.to_s, staff_note: note)
      end
    end
  end
end
