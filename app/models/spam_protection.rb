require "openssl"

class SpamProtection
  class Blocked < PostingPolicy::Blocked
    attr_reader :signal

    def initialize(signal, message)
      @signal = signal
      super(message)
    end
  end

  SIGNUP_WINDOW = 10.minutes
  REPEAT_LENGTH = 40

  def self.check_registration!(remote_ip, trap)
    settings = SpamSetting.current
    return unless settings.enabled?
    if settings.signup_honeypot? && ![nil, ""].include?(trap)
      SpamActivity.record!("registration", "honeypot")
      raise Blocked.new("honeypot", I18n.t("spam_members.honeypot"))
    end
    return unless settings.signup_attempts.positive?

    # Expiring local cache only. The keyed value is never written to the board database.
    key = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.key_generator.generate_key("signup-spam", 32), remote_ip.to_s)
    attempts = Rails.cache.increment("signup-spam:#{key}", 1, expires_in: SIGNUP_WINDOW)
    return unless attempts && attempts > settings.signup_attempts

    SpamActivity.record!("registration", "signup_rate")
    raise Blocked.new("signup_rate", I18n.t("spam_members.signup_rate"))
  end

  def self.check_name!(name)
    if SpamSetting.current.enabled? && SpamRule.reserved?(name.to_s.strip)
      raise Blocked.new("reserved_name", I18n.t("spam_rules.reserved"))
    end
  end

  def self.check_signup_email!(email)
    settings = SpamSetting.current
    return unless settings.enabled? && settings.email_domain_rules.any?

    host = email.to_s.split("@").last.to_s.strip.downcase.delete_suffix(".")
    if matches_domain?(settings.email_domain_rules, host)
      raise Blocked.new("email_domain", I18n.t("spam_members.email_domain"))
    end
  end

  def self.post_signal(member, texts, digest)
    settings = SpamSetting.current
    return unless settings.enabled? && !member.staff?

    newcomer = settings.newcomer?(member)
    each_post_match(settings, texts, newcomer: newcomer) { |signal, _| return signal }
    return unless newcomer
    if settings.repeat_post_review? && normalized(texts.first).length >= REPEAT_LENGTH &&
        Submission.where(member: member, created_at: 24.hours.ago.., body_digest: digest).exists?
      "repeat"
    end
  end

  # Publication stops at the first match. An owner testing a sample can
  # inspect the remaining matches too. Neither path needs an author's history
  # to check the text itself.
  def self.each_post_match(settings, texts, newcomer:, &block)
    return enum_for(__method__, settings, texts, newcomer: newcomer) unless block
    return unless settings.enabled?

    each_content_match(settings, texts, &block)
    words = SpamRule.matching(texts)
    yield "word_rule", words if words.any?
    if newcomer
      links = link_count(texts)
      yield "links", links if links > settings.new_member_links
    end
  end

  def self.check_edit!(member, previous, text, forum_post: false)
    settings = SpamSetting.current
    return unless settings.enabled? && !member.staff?

    # Let an author correct wording in an already reviewed post. Any newly
    # introduced rule match or increase over the link allowance is blocked.
    new_domains = matched_domains(settings, [text]) - matched_domains(settings, [previous])
    new_phrases = matched_phrases(settings, [text]) - matched_phrases(settings, [previous])
    raise Blocked.new("domain", I18n.t("spam_members.edit_domain")) if new_domains.any?
    raise Blocked.new("phrase", I18n.t("spam_members.edit_phrase")) if new_phrases.any?
    if forum_post && SpamRule.flagged?([text], previous: previous)
      raise Blocked.new("word_rule", I18n.t("spam_rules.edit_blocked"))
    end
    if settings.newcomer?(member) && link_count([text]) > settings.new_member_links && link_count([text]) > link_count([previous])
      raise Blocked.new("links", I18n.t("spam_members.edit_links", count: settings.new_member_links))
    end
  end

  def self.check_message!(sender, peer, text, recent)
    settings = SpamSetting.current
    return unless settings.enabled? && !sender.staff?

    check_content!(settings, [text])
    return unless settings.newcomer?(sender)
    check_new_links!(settings, text)

    check_contacts!(sender, peer, recent, settings.new_contact_limit) if settings.new_contact_limit.positive?
    fingerprint = normalized(text)
    return unless settings.repeated_messages? && fingerprint.length >= REPEAT_LENGTH

    matches = recent.where.not(recipient: peer).limit(60).to_a.select { |message| normalized(message.body) == fingerprint }
    if matches.map(&:recipient_id).uniq.length >= 2
      raise Blocked.new("repeat", I18n.t("spam_members.repeated_message"))
    end
  end

  # Count introductions in the last day, even after the recipient replies.
  # A reply to an incoming letter does not use a slot.
  def self.check_contacts!(sender, peer, recent, limit)
    peers = recent.distinct.pluck(:recipient_id)
    return if peers.size < limit

    at = Time.current.utc
    history = PrivateMessage.delivery_history(sender, peers | [peer.id], at: at)
    return if history.key?(peer.id)

    contacts = history.values.count { |from, first| from == sender.id && first >= at - 24.hours }
    raise Blocked.new("contacts", I18n.t("spam_members.contacts")) if contacts >= limit
  end

  def self.check_chat!(sender, text, recent)
    settings = SpamSetting.current
    return unless settings.enabled? && !sender.staff?

    check_content!(settings, [text])
    return unless settings.newcomer?(sender)
    check_new_links!(settings, text)
    if settings.new_chat_limit.positive? && recent.limit(settings.new_chat_limit).count >= settings.new_chat_limit
      raise Blocked.new("chat_rate", I18n.t("spam_members.chat_rate"))
    end
  end

  def self.check_content!(settings, texts)
    case content_signal(settings, texts)
    when "domain"
      raise Blocked.new("domain", I18n.t("spam_members.domain"))
    when "phrase"
      raise Blocked.new("phrase", I18n.t("spam_members.phrase"))
    end
  end

  def self.check_new_links!(settings, text)
    if link_count([text]) > settings.new_member_links
      raise Blocked.new("links", I18n.t("spam_members.contribution_links", count: settings.new_member_links))
    end
  end

  def self.content_signal(settings, texts)
    each_content_match(settings, texts) { |signal, _| return signal }
    nil
  end

  def self.each_content_match(settings, texts)
    domains = matched_domains(settings, texts)
    yield "domain", domains if domains.any?
    phrases = matched_phrases(settings, texts)
    yield "phrase", phrases if phrases.any?
  end

  def self.matched_domains(settings, texts)
    return [] if settings.domain_rules.empty?

    hosts = texts.flat_map do |text|
      text.to_s.scan(%r{https?://[^\s<>"'\[\]|)]+}i).filter_map do |url|
        # A non-ASCII path does not change the host. Ignore ordinary
        # sentence punctuation when the address ends with a bare domain.
        address = url.sub(/[.,;!]+\z/, "")
        authority = address[%r{\Ahttps?://[^/?#]+}i]
        URI.parse(authority).host&.downcase&.delete_suffix(".") if authority
      rescue URI::Error
        nil
      end
    end
    settings.domain_rules.select { |domain| hosts.any? { |host| matches_domain?([domain], host) } }
  end

  def self.matches_domain?(domains, host)
    domains.any? { |domain| host == domain || host.end_with?(".#{domain}") }
  end

  def self.matched_phrases(settings, texts)
    return [] if settings.phrase_rules.empty?

    normalized_texts = texts.map { |text| normalized(text) }
    settings.phrase_rules.select { |phrase| normalized_texts.any? { |text| text.include?(phrase) } }
  end

  def self.normalized(text) = text.to_s.downcase.squish
  def self.link_count(texts) = texts.sum { |text| PostingPolicy.link_count(text) }
  private_class_method :check_content!, :check_new_links!, :content_signal, :each_content_match,
    :matched_domains, :matches_domain?, :matched_phrases, :normalized, :link_count
end
