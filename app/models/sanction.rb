class Sanction < ApplicationRecord
  class Conflict < StandardError; end

  DURATIONS = { "15" => "15 minutes", "60" => "1 hour", "1440" => "1 day",
    "10080" => "7 days", "43200" => "30 days", "ban" => "Permanent ban" }.freeze
  LABELS = { "suspend" => "Suspended", "ban" => "Banned", "lift" => "Restriction lifted" }.freeze

  belongs_to :member
  belongs_to :actor, class_name: "Member"
  encrypts :reason
  validates :kind, inclusion: { in: LABELS.keys }
  validates :reason, presence: true, length: { maximum: 1000 },
    format: { without: /[[:cntrl:]&&[^\n\t]]/, message: "contains an invalid control character" }

  def self.revision(member)
    Digest::SHA256.hexdigest([member.id, member.name, member.suspended_at&.iso8601(6),
      member.suspended_until&.iso8601(6), where(member_id: member.id).maximum(:id)].to_json)
  end

  def self.record!(actor:, member:, revision:, reason:, duration: nil, confirm_name: nil, lift: false)
    Member.uncached do
      member.with_lock do
        owner = Member.lock.find(actor.id)
        raise ForumWrite::Forbidden unless owner.staff? && owner.login_allowed? && !member.staff?
        raise Conflict unless revision == self.revision(member) && member.suspended? == lift

        event = new(actor: owner, member: member, reason: reason.to_s.gsub(/\r\n?/, "\n").strip)
        now = Time.current
        if lift
          event.kind = "lift"
        elsif !member.login_allowed?
          raise ForumWrite::Forbidden
        elsif !DURATIONS.key?(duration)
          event.errors.add(:base, I18n.t("moderation_forms.choose_suspension"))
        elsif duration == "ban"
          event.kind = "ban"
          event.errors.add(:base, I18n.t("moderation_forms.confirm_account")) unless confirm_name == member.name
        else
          event.kind = "suspend"
          event.expires_at = now + duration.to_i.minutes
        end
        raise ActiveRecord::RecordInvalid, event if event.errors.any?

        event.save!
        member.update!(suspended_at: lift ? nil : now, suspended_until: event.expires_at)
        event
      end
    end
  end
end
