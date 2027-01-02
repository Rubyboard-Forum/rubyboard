class SessionsController < ApplicationController
  include DiscussionReturn
  helper_method :discussion_target
  before_action :redirect_signed_in, only: [:new, :create]
  before_action :require_member, only: [:index, :destroy, :revoke_all]
  rate_limit to: 15, within: 5.minutes, only: :create, name: "ip", with: :slow_down
  rate_limit to: 6, within: 5.minutes, only: :create, name: "account", with: :slow_down,
    by: -> { Digest::SHA256.hexdigest(login_member ? "member:#{login_member.id}" : "unknown:#{identifier}") }

  def new
  end

  def create
    password = submitted_secret(:password)
    return invalid_login if identifier.blank?
    member = login_member
    unless member&.password_digest?
      Member.new(password: password) # Keep the BCrypt cost for unknown names and sample profiles.
      return invalid_login
    end
    return invalid_login unless member.matches_password?(password)
    if member.email_less_status == "pending" && !member.suspended?
      flash.now[:alert] = I18n.t("account_flow.session.pending")
      return render :new, status: :unprocessable_content
    end

    digest = member.password_digest
    member.with_lock do
      return invalid_login unless member.login_allowed? && member.password_digest == digest
      if member.staff? && !local_setup_optional?(member)
        remember_guest_language(member.locale)
        reset_session
        session[:discussion_target] = discussion_target if discussion_target.present?
        session[:pending_id] = member.id
        session[:challenge_at] = Time.current.to_i
        session[:challenge] = SecureRandom.urlsafe_base64(32)
        member.update!(pending_challenge_digest: Digest::SHA256.hexdigest(session[:challenge] + digest))
        redirect_to new_two_factor_path, status: :see_other
      else
        start_session_for(member)
        redirect_to after_sign_in_path(member, discussion_target), status: :see_other
      end
    end
  end

  def index
    @logins = current_member.sessions.active.order(last_seen_at: :desc)
  end

  def destroy
    login = params[:id] ? current_member.sessions.find(params[:id]) : current_login
    login.destroy!
    if login == current_login
      sign_out
    else
      redirect_to sessions_path, notice: I18n.t("account_flow.session.device_signed_out"), status: :see_other
    end
  end

  def revoke_all
    current_member.with_lock { current_member.revoke_sessions! }
    sign_out
  end

  private

  def local_setup_optional?(member)
    return false unless Rails.env.development? && request.local?
    return false unless %w[localhost 127.0.0.1 ::1].include?(request.host)
    return false if member.two_factor_enabled?

    # Bind the opt-in to this account even if the development database is reseeded.
    path = Rails.root.join("storage/development_password_only_owner")
    path.read.strip == "#{member.id}:#{member.created_at.utc.iso8601(6)}"
  rescue SystemCallError
    false
  end

  def sign_out
    remember_guest_language(current_member.locale) if current_member
    reset_session
    redirect_to root_path, notice: I18n.t("account_flow.session.signed_out"), status: :see_other
  end

  def identifier
    @identifier ||= params[:email].to_s.strip.downcase
  end

  def login_member
    return @login_member if defined?(@login_member)
    @login_member = Member.find_by_login(identifier)
  end

  def invalid_login
    flash.now[:alert] = I18n.t("account_flow.session.invalid")
    render :new, status: :unprocessable_content
  end

  def slow_down
    response.set_header("Retry-After", "300")
    flash.now[:alert] = I18n.t("account_flow.session.limited")
    render :new, status: :too_many_requests
  end
end
