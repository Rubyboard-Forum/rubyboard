# The runner can overlap with another tick. Reserve a fixed range under a
# short write lock, then release the database before calling the transport.
class AlertDispatch
  BACKOFF = [5.minutes, 30.minutes, 2.hours, 8.hours].freeze
  LEASE = 10.minutes

  def self.run(scope = AlertMail.all)
    totals = Hash.new(0)
    # A worker started without SMTP must leave due alerts for a configured run.
    return totals unless AlertMailer.perform_deliveries

    scope.where(due_at: ..Time.current).where(<<~SQL).find_each do |preference|
      alert_mails.batch_end IS NOT NULL OR EXISTS (
        SELECT 1 FROM alerts
        WHERE alerts.member_id = alert_mails.member_id AND alerts.id > alert_mails.through_id
      )
    SQL
      totals[new(preference).call] += 1
    end
    totals
  end

  def initialize(preference)
    @preference = preference
    @lease = SecureRandom.hex(16)
  end

  def call
    return :skipped unless claim
    counts = eligible_alerts.group(:reason).count
    return finish(:skipped) if counts.empty?
    return :skipped unless claimed.exists?

    begin
      AlertMailer.summary(@preference, counts).deliver_now
    rescue StandardError => error
      Rails.logger.warn("Alert mail delivery failed (#{error.class})")
      return failed
    end
    finish(:sent)
  end

  private

  def claim
    @preference.with_lock(requires_new: true) do
      return false unless @preference.due_at && @preference.due_at <= Time.current
      Alert.lock_mail_cursor! unless @preference.batch_end
      last = @preference.batch_end || Alert.where(member_id: @preference.member_id).maximum(:id)
      return false unless last && last > @preference.through_id

      @preference.update!(batch_end: last, lease: @lease, due_at: LEASE.from_now)
    end
  rescue ActiveRecord::LockWaitTimeout
    false
  end

  def eligible_alerts
    member = @preference.member
    return Alert.none unless AlertMail.eligible?(member) && @preference.address_matches?

    followed = TopicFollow.where(member: member, kind: "subscription").select(:topic_id)
    topics = ForumMute.excluding_muted(Topic.where(id: followed), member)
    replies = Post.where(topic_id: topics.select(:id)).select(:id)
    watched = ForumWatch.where(member: member).select(:forum_id)
    watched_topics = ForumMute.excluding_muted(Topic.where(forum_id: watched), member)
    new_topics = Post.where(topic_id: watched_topics.select(:id)).select(:id)
    enabled = member.alert_choices.select { |_, active| active }.keys
    pending = Alert.visible_to(member).unread.where(reason: enabled, id: (@preference.through_id + 1)..@preference.batch_end)
    pending.where(reason: "mention").or(pending.where(reason: "reply", post_id: replies))
      .or(pending.where(reason: "new_topic", post_id: new_topics))
  end

  def claimed
    AlertMail.where(id: @preference.id, lease: @lease)
  end

  def failed
    delay = BACKOFF[@preference.failures]
    return finish(:discarded) unless delay

    claimed.update_all(lease: nil, due_at: delay.from_now, failures: @preference.failures + 1, updated_at: Time.current)
    :retry
  end

  def finish(result)
    claimed.update_all(through_id: @preference.batch_end, batch_end: nil, lease: nil,
      failures: 0, due_at: @preference.next_due, updated_at: Time.current)
    result
  end
end
