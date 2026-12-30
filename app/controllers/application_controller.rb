class ApplicationController < ActionController::Base
  before_action :check_installation
  around_action :with_forum_access
  around_action :reading_preferences
  include BoardAppearance
  helper_method :current_member, :current_login, :forum_access, :board_config
  helper_method :first_post_review_required?, :draft_only?, :post_awaiting_review?

  rescue_from ActiveRecord::RecordNotFound do
    I18n.with_locale(display_locale) do
      access_error(:not_found, I18n.t("ui.page_not_found"), I18n.t("ui.page_unavailable"))
    end
  end

  rescue_from PostingPolicy::Blocked do |error|
    I18n.with_locale(display_locale) do
      access_error(:unprocessable_content, I18n.t("spam_members.posting_controls"), error.message)
    end
  end

  rescue_from ForumWrite::Forbidden, with: :forbidden

  rescue_from ActiveRecord::LockWaitTimeout do
    I18n.with_locale(display_locale) do
      message = I18n.t("ui.write_busy")
      if request.format.json?
        response.set_header("Retry-After", "1")
        render json: { error: message }, status: :service_unavailable
      else
        access_error(:conflict, message, I18n.t("ui.write_busy_retry"))
      end
    end
  end

  rescue_from ActionController::TooManyRequests do
    response.set_header("Retry-After", "600")
    render plain: I18n.t("spam_members.request_rate", locale: display_locale),
      status: :too_many_requests
  end

  private

  # Rails merges the query string with form data. A credential must come
  # from a single form field, never from a link or a collection.
  def submitted_secret(key)
    value = request.request_parameters[key]
    value.is_a?(String) ? value : ""
  end

  # A browser can request a page before anyone opens it. Such requests must
  # not consume unread posts, alerts or messages.
  def reader_visit?
    !@preview_extension && request.get? && document_request?
  end

  # Owners can compare a real forum and a thread in an inactive skin
  # without marking either page as read or changing anybody's preference.
  def preview_skin
    return unless params[:theme_preview].present?
    raise ActiveRecord::RecordNotFound unless current_member&.staff?

    preview_extension!(params[:theme_preview].to_s)
  end

  def document_request?
    destination = request.get_header("HTTP_SEC_FETCH_DEST")
    return false if request.head? || request.xhr? || background_request?
    return accepts_html? if destination == "document"

    destination.nil? && request.format.html?
  end

  def background_request?
    %w[Sec-Purpose Purpose X-Moz].any? { |header| request.headers[header].to_s.match?(/prefetch|prerender/i) }
  end

  def set_pagination(total, per_page:, default: 1)
    pagination = Pagination.new(total, per_page: per_page, requested: params[:page], default: default)
    @page = pagination.page
    @pages = pagination.pages
    @offset = pagination.offset
  end

  def forbidden
    I18n.with_locale(display_locale) do
      access_error(:forbidden, I18n.t("ui.permission_denied"), I18n.t("ui.cannot_perform_action"))
    end
  end

  # Do not render breadcrumbs, a resource title, or pending flash messages
  # when a private URL is unavailable.
  def access_error(status, heading, message)
    return head status unless request.format.html?

    render "errors/access", layout: false, status: status, locals: { heading: heading, message: message }
  end

  def with_forum_access(&action)
    ForumAccess.with_request_cache(&action)
  end

  def forum_access
    ForumAccess.for(current_member)
  end

  # Call only after loading a guest-readable HTML page. Keep alternate
  # formats, search results, quoted replies and old query links out.
  def public_page(path, page: nil)
    return unless request.get? || request.head?
    return unless board_config.allow_public_index? && !current_member && accepts_html?
    return unless request.path == path
    if request.query_parameters.any?
      return unless page && request.query_parameters == { "page" => page.to_s }
      path = "#{path}?page=#{page}" if page > 1
    end

    @canonical_url = request.base_url + path
    response.headers.delete("X-Robots-Tag")
  end

  # Net::HTTP and some feed readers send a literal */* Accept header.
  # Rails can render the HTML template for it without allowing a JSON endpoint.
  def accepts_html?
    request.format == Mime[:html] || request.format == Mime::ALL
  end

  def check_installation
    response.headers["X-Robots-Tag"] = "noindex"
    response.headers["Referrer-Policy"] = "strict-origin"
    response.headers["Cache-Control"] = "no-store"
    if Rails.env.production?
      head :forbidden unless request.ssl? && request.host == ENV.fetch("RUBYBOARD_HOST") && request.port == 443
      return
    end
    permitted = Rails.env.development? || Rails.env.test? ||
      (Rails.env.staging? && request.get_header("rubyboard.staging") == true && request.ssl?)
    head :forbidden unless permitted && request.local?
  end

  # This is a display hint only. Writes check again inside the transaction.
  def first_post_review_required?
    return @review_required if defined?(@review_required)

    @review_required = current_member&.needs_first_post_review?(board_config)
  end

  def post_awaiting_review?
    return @post_awaiting_review if defined?(@post_awaiting_review)

    @post_awaiting_review = current_member && PostReview.pending.exists?(member: current_member)
  end

  def draft_only?
    board_config.read_only? || post_awaiting_review?
  end

  def board_config
    @board_config ||= BoardSetting.current
  end

  # Language is a presentation preference, independent of login state and
  # session rotation. Do not select an account's locale from a submitted
  # username until its credentials have actually been verified.
  def display_locale
    current_member&.locale || guest_language
  end

  def guest_language
    choice = params[:language]
    if request.get? && choice.is_a?(String) && ReadingPreferences::LOCALES.include?(choice)
      remember_guest_language(choice)
      return choice
    end
    language = cookies.signed[:rubyboard_language]
    ReadingPreferences::LOCALES.include?(language) ? language : I18n.default_locale
  end

  def remember_guest_language(language)
    return unless ReadingPreferences::LOCALES.include?(language)
    known = cookies.signed[:rubyboard_language]
    return if known == language || (known.nil? && language == I18n.default_locale.to_s)

    cookies.signed[:rubyboard_language] = { value: language, expires: 1.year.from_now,
      httponly: true, same_site: :lax, secure: request.ssl? }
  end

  def reading_preferences(&action)
    I18n.with_locale(display_locale) do
      Time.use_zone(MemberClock.resolve(current_member&.time_zone || board_config.time_zone), &action)
    end
  end

  def current_login
    return @current_login if defined?(@current_login)
    # Asset requests and background reply checks do not imply a reader is present.
    @current_login = Session.lookup(session[:login_token], activity: document_request?)
  end

  def current_member
    current_login&.member
  end

  def require_member
    redirect_to new_session_path, alert: I18n.t("ui.sign_in_required"), status: :see_other unless current_member
  end

  def require_staff
    require_member
    forbidden unless performed? || current_member.staff?
  end

  def redirect_signed_in
    redirect_to root_path, status: :see_other if current_member
  end

  def start_session_for(member)
    remember_guest_language(member.locale)
    reset_session
    token = SecureRandom.urlsafe_base64(32)
    member.update_column(:pending_challenge_digest, nil) if member.pending_challenge_digest?
    @current_login = member.sessions.create!(token_digest: Digest::SHA256.hexdigest(token),
      user_agent: request.user_agent.to_s.first(300), last_seen_at: Time.current)
    session[:login_token] = token
  end

  def pending_member
    return if session[:challenge_at].to_i <= 5.minutes.ago.to_i || session[:challenge].blank?
    member = Member.find_by(id: session[:pending_id])
    return unless member&.login_allowed? && member.staff?
    digest = Digest::SHA256.hexdigest(session[:challenge] + member.password_digest)
    member if ActiveSupport::SecurityUtils.secure_compare(member.pending_challenge_digest.to_s, digest)
  end
end
