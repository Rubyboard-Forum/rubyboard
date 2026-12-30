class Admin::ImportedSiteSettingsController < Admin::BaseController
  FIELDS = %w[name tagline announcement topics_per_page posts_per_page time_zone].freeze

  before_action :load_source

  def show
    prepare_review
  end

  def update
    prepare_review
    revision = params[:revision]
    return conflict unless revision.is_a?(String) && revision == @settings.revision

    keys = params[:keys]
    unless keys.is_a?(Array) && keys.present? && keys.uniq.size == keys.size &&
        keys.all? { |key| key.is_a?(String) && @differences.include?(key) }
      return invalid_selection
    end
    @imported.apply!(keys: keys, revision: revision)
    redirect_to admin_imported_site_setting_path(@imported.source), status: :see_other, notice: t("imported_site_settings.applied")
  rescue ImportedSiteSetting::Conflict
    conflict
  rescue ImportedSiteSetting::Invalid
    invalid_selection
  end

  private

  def load_source
    @imported = ImportedSiteSetting.find_by!(source: params[:source])
    @has_audit = ImportReference.exists?(source: @imported.source, kind: "forum")
  end

  def prepare_review
    @settings = BoardSetting.uncached { BoardSetting.current }
    @fields = @imported.fields
    @proposals = @imported.proposals.slice(*FIELDS)
    @differences = FIELDS.select { |key| @proposals.key?(key) && @settings[key] != @proposals[key] }
  end

  def conflict
    prepare_review
    flash.now[:alert] = t("imported_site_settings.conflict")
    render :show, status: :conflict
  end

  def invalid_selection
    prepare_review
    flash.now[:alert] = t("imported_site_settings.invalid_selection")
    render :show, status: :unprocessable_content
  end
end
