class Admin::SpamSettingsController < Admin::BaseController
  FIELDS = %i[enabled signup_honeypot signup_attempts new_member_days new_member_posts new_member_links
    repeat_post_review new_contact_limit repeated_messages new_chat_limit email_domains domains phrases].freeze

  def show
    @settings = SpamSetting.current
    load_activity
  end

  def update
    @settings = SpamSetting.current
    return conflict unless params[:revision] == @settings.revision

    @settings.assign_attributes(params.expect(spam_setting: FIELDS))
    if @settings.save
      redirect_to admin_spam_settings_path, notice: I18n.t("spam_staff.settings.saved"), status: :see_other
    else
      load_activity
      render :show, status: :unprocessable_content
    end
  rescue ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
    conflict
  end

  private

  def load_activity
    @activity = SpamActivity.recent.group(:surface, :signal).sum(:total)
    flagged = PostReview.queue_for(current_member).where.not(spam_signal: nil)
    @waiting_by_signal = flagged.group(:spam_signal).count
    @pending = @waiting_by_signal.values.sum

    # Include completed reviews from the same submission window, preserving
    # the reviewer's forum and authorship restrictions. Fetch counts only.
    now = Time.now.utc
    start = now.beginning_of_day - (SpamActivity::WINDOW - 1).days
    results = flagged.unscope(where: :decision).where(created_at: start..now).group(:spam_signal, :decision).count
    @outcomes = {}
    results.each do |(signal, decision), count|
      (@outcomes[signal] ||= Hash.new(0))[decision || "pending"] = count
    end
  end

  def conflict
    show
    flash.now[:alert] = I18n.t("spam_staff.settings.conflict")
    render :show, status: :conflict
  end
end
