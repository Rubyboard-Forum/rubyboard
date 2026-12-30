class Admin::BoardSettingsController < Admin::BaseController
  MAINTENANCE_TIMES = %i[maintenance_starts_at maintenance_ends_at].freeze

  before_action :load_imported_sources

  def show
    @settings = BoardSetting.current
  end

  def update
    @settings = BoardSetting.current
    return conflict unless params[:revision] == @settings.revision

    permitted = %i[name tagline announcement abuse_contact_email time_zone topics_per_page posts_per_page
      read_only review_first_post links_per_post posts_per_minute post_thanks_enabled] + MAINTENANCE_TIMES
    permitted << :public_indexing if BoardSetting.public_index_available?
    fields = params.expect(board_setting: permitted)
    if fields.key?(:public_indexing) && !%w[0 1].include?(fields[:public_indexing].to_s)
      return head :bad_request
    end
    @settings.assign_attributes(fields.except(*MAINTENANCE_TIMES))
    assign_maintenance_times if @settings.has_attribute?(:maintenance_starts_at)
    if @settings.errors.empty? && @settings.save
      redirect_to admin_board_settings_path, status: :see_other, notice: t("board_publication.saved")
    else
      render :show, status: :unprocessable_content
    end
  rescue ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
    conflict
  end

  private

  def load_imported_sources
    @imported_sources = ImportedSiteSetting.order(:source).pluck(:source)
  end

  # datetime-local carries no offset. Parse in UTC even for owners whose
  # profile zone skips or repeats the selected hour during a clock change.
  def assign_maintenance_times
    MAINTENANCE_TIMES.each do |field|
      next unless params[:board_setting].key?(field)
      raw = params[:board_setting][field]
      if raw == ""
        @settings[field] = nil
        next
      end
      raise ArgumentError unless raw.is_a?(String) && raw.match?(/\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}\z/)

      time = Time.iso8601("#{raw}:00Z")
      raise ArgumentError unless time.year.positive? && time.strftime("%Y-%m-%dT%H:%M") == raw
      @settings[field] = time
    rescue ArgumentError
      @settings.errors.add(field, t("board_publication.invalid_time"))
    end
  end

  def conflict
    @settings = BoardSetting.current
    flash.now[:alert] = t("board_publication.conflict")
    render :show, status: :conflict
  end
end
