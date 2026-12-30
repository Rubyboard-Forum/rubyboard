class PostingPolicy
  class Blocked < StandardError; end
  class Flood < Blocked; end

  def self.check_open!(settings = BoardSetting.current)
    raise Blocked, I18n.t("spam_members.posting_paused") if settings.read_only?
  end

  def self.link_count(text) = text.to_s.scan(%r{https?://}i).length
  def self.exceeds_link_limit?(text, settings) = link_count(text) > settings.links_per_post

  def self.check_links!(text, settings = BoardSetting.current)
    check_open!(settings)
    if exceeds_link_limit?(text, settings)
      raise Blocked, I18n.t("spam_members.post_links", count: settings.links_per_post)
    end
  end

  # Distinguish replies from new topics and include poll choices and duration.
  def self.check!(member, text, settings, subject: "", poll: {})
    check_links!(text, settings)
    signature = [text, subject, *poll.values_at(:poll_question, :poll_options, :poll_days)]
    digest = Digest::SHA256.hexdigest(signature.map { |value| value.to_s.downcase.squish }.to_json)
    recent = Submission.where(member: member).where(created_at: 1.minute.ago..)
    if recent.limit(settings.posts_per_minute).count >= settings.posts_per_minute
      raise Flood, I18n.t("spam_members.publication_rate")
    end
    if recent.exists?(body_digest: digest)
      raise Flood, I18n.t("spam_members.repeated_post")
    end
    digest
  end
end
