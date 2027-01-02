class OwnerSetup < ApplicationRecord
  class Invalid < StandardError; end

  def self.issue!
    transaction do
      raise Invalid, I18n.t("account_flow.setup.already") if Member.exists?
      token = SecureRandom.urlsafe_base64(32)
      find_or_initialize_by(id: 1).update!(token_digest: Digest::SHA256.hexdigest(token), expires_at: 30.minutes.from_now)
      token
    end
  end

  def valid_code?(code)
    return false unless code.is_a?(String) && code.bytesize <= 64 && expires_at.future?

    ActiveSupport::SecurityUtils.secure_compare(token_digest, Digest::SHA256.hexdigest(code.strip))
  end

  def self.install!(params)
    transaction do
      setup = lock.find(1)
      raise ActiveRecord::RecordNotFound if Member.exists?
      unless setup.valid_code?(params[:token])
        raise Invalid, I18n.t("account_flow.setup.invalid")
      end

      if params[:announcement_replies] == "0"
        StarterAnnouncement.initial_grant.lock.first&.update!(can_reply: false, can_edit: false)
      end
      # Never reopen an existing board or overwrite a policy saved in another tab.
      if RegistrationSetting.offer_email_signup?
        mode = params[:email_signup] == "1" ? "open" : "closed"
        RegistrationSetting.insert_all([{ id: 1, mode: mode }], unique_by: :id)
      end
      BoardSetting.current.update!(name: params[:board_name].to_s, tagline: params[:tagline].to_s)
      Member.create!(name: params[:owner_name].to_s, role: "owner", email_less_status: "active", locale: I18n.locale.to_s,
        password: params[:password].to_s, password_confirmation: params[:password_confirmation].to_s)
      setup.destroy!
    end
  end
end
