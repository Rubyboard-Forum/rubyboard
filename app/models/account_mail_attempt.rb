require "ipaddr"
require "openssl"

class AccountMailAttempt < ApplicationRecord
  class Blocked < StandardError; end

  # Rolling limits per ten minutes and per day, shared by every account email.
  RECIPIENT = [3, 6].freeze
  SOURCE = [10, 40].freeze
  SENDER = [10, 40].freeze
  BOARD = [30, 250].freeze

  # Charge once before changing a link. SMTP runs after commit. A reservation
  # covers exactly one delivery to the real address, never its other aliases.
  class Permit
    def initialize(email)
      @email = email
    end

    def use!(destinations)
      raise Blocked unless @email && destinations == [@email]
      @email = nil
    end
  end
  private_constant :Permit

  def self.reserve!(email:, source:, sender: nil)
    unless email.is_a?(String) && email.bytesize <= 254 && URI::MailTo::EMAIL_REGEXP.match?(email)
      raise Blocked
    end
    attributes = {
      recipient_key: digest("recipient", mailbox(email)),
      source_key: digest("source", source == :board ? "board" : network(source)),
      sender_key: (digest("sender", sender.id) if sender)
    }

    transaction(requires_new: true) do
      uncached do
        reserve_slot!(attributes)
        MailBudget.reserve!(1, account: true)
        permit = Permit.new(email)
        block_given? ? yield(permit) : permit
      end
    end
  rescue MailBudget::Exhausted
    raise Blocked
  rescue ActiveRecord::RecordNotUnique
    raise
  rescue ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished => error
    Rails.logger.warn("Account mail reservation unavailable (#{error.class})")
    raise Blocked
  end

  # Local request throttling counts guesses too. A stranger at another IP
  # must not learn whether this address has recently requested a link.
  def self.request_key(ip, email)
    digest("form", "#{ip}\0#{email}")
  end

  class << self
    private

    def reserve_slot!(attributes)
      with_connection do |db|
        case db.adapter_name
        when "PostgreSQL"
          TableLock.with_retry { db.execute("LOCK TABLE account_mail_attempts IN SHARE ROW EXCLUSIVE MODE NOWAIT") }
        when "SQLite"
          # The expiry DELETE below is the first statement and takes the write lock.
        else
          raise Blocked
        end
      end
      now = Time.current.utc
      where(attempted_at: ..(now - 24.hours)).delete_all
      since = now - 10.minutes
      check!(all, BOARD, since)
      recipient = where(recipient_key: attributes.fetch(:recipient_key))
      raise Blocked if recipient.where("attempted_at > ?", now - 1.minute).exists?
      check!(recipient, RECIPIENT, since)
      check!(where(source_key: attributes.fetch(:source_key)), SOURCE, since)
      check!(where(sender_key: attributes[:sender_key]), SENDER, since) if attributes[:sender_key]
      create!(**attributes, attempted_at: now)
    end

    def check!(attempts, limits, since)
      burst, day = limits
      raise Blocked if attempts.count >= day || attempts.where("attempted_at > ?", since).count >= burst
    end

    def mailbox(email)
      name, domain = email.downcase.split("@", 2)
      name = name.partition("+").first
      if %w[gmail.com googlemail.com].include?(domain)
        name = name.delete(".")
        domain = "gmail.com"
      end
      "#{name}@#{domain}"
    end

    def network(source)
      raise Blocked unless source.is_a?(String) && !source.include?("/")
      ip = IPAddr.new(source).native
      ip.ipv6? ? ip.mask(64).to_s : ip.to_s
    rescue IPAddr::Error
      raise Blocked
    end

    def digest(scope, value)
      key = Rails.application.key_generator.generate_key("account-mail", 32)
      OpenSSL::HMAC.hexdigest("SHA256", key, "#{scope}\0#{value}")
    end
  end
end
