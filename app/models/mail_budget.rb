class MailBudget < ApplicationRecord
  self.primary_key = "month"
  class Exhausted < StandardError; end

  def self.period = Time.now.utc.strftime("%Y-%m")
  def self.limit = Integer(ENV.fetch("RUBYBOARD_MAIL_LIMIT", "0"), 10)
  def self.used = where(month: period).pick(:attempts).to_i

  # Charge for SMTP attempts, including retries. Reserve the last tenth
  # for registration and account recovery. Store no recipient addresses.
  def self.reserve!(recipients, account: false)
    ceiling = limit
    return if ceiling.zero?
    ceiling = ceiling * 9 / 10 unless account
    key = period
    transaction do
      insert_all([{ month: key, attempts: 0 }], unique_by: :month)
      updated = where(month: key).where("attempts <= ?", ceiling - recipients)
        .update_all(["attempts = attempts + ?", recipients])
      raise Exhausted, "Monthly delivery budget reached." unless updated == 1
    end
  end
end
