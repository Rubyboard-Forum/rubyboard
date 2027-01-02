class TwoFactorsController < ApplicationController
  include DiscussionReturn
  helper_method :discussion_target
  before_action :load_challenge
  rate_limit to: 5, within: 5.minutes, by: -> { @member.id }, with: :slow_down, only: :create

  def new
    return if @member.two_factor_enabled?

    if session[:setup_challenge] != @member.pending_challenge_digest
      session[:setup_challenge] = @member.pending_challenge_digest
      session[:setup_key] = ROTP::Base32.random
    end
    @setup_key = session[:setup_key]
  end

  def create
    code = request.request_parameters[:otp_code].to_s.strip
    target = session[:discussion_target]
    result = @member.with_lock do
      # Another login, revocation or account recovery may have won the lock.
      next :expired unless pending_member == @member

      if @member.two_factor_enabled?
        next :invalid unless @member.consume_second_factor(code)
      else
        next :expired unless session[:setup_challenge] == @member.pending_challenge_digest
        @setup_key = session[:setup_key]
        @recovery_codes = @member.enrol_second_factor(@setup_key, code)
        next :invalid unless @recovery_codes

        @member.revoke_sessions!
      end
      start_session_for(@member)
      :accepted
    end

    case result
    when :expired
      expired
    when :invalid
      flash.now[:alert] = I18n.t("account_flow.second_factor.invalid")
      render :new, status: :unprocessable_content
    when :accepted
      @destination = after_sign_in_path(@member, target)
      if @recovery_codes
        # The challenge form needs the usual same-site Origin on submit.
        # This one-time sheet has no credential form.
        response.headers["Referrer-Policy"] = "no-referrer"
        render :recovery_codes, layout: "recovery_codes"
      else
        redirect_to @destination, status: :see_other
      end
    end
  end

  private

  def load_challenge
    response.headers["Cache-Control"] = "private, no-store"
    return head :not_acceptable unless accepts_html?

    @member = pending_member
    expired unless @member
  end

  def slow_down
    response.headers["Retry-After"] = "300"
    flash.now[:alert] = I18n.t("account_flow.second_factor.limited")
    render "sessions/new", status: :too_many_requests
  end

  def expired
    session.delete(:setup_key)
    session.delete(:setup_challenge)
    redirect_to new_session_path, alert: I18n.t("account_flow.second_factor.expired"), status: :see_other
  end
end
