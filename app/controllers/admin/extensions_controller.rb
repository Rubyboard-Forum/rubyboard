class Admin::ExtensionsController < Admin::BaseController
  before_action :load_package, only: %i[edit configure copy update download destroy offer]
  rescue_from BoardExtension::Invalid do |error|
    flash.now[:alert] = error.message
    if action_name == "configure"
      @package.reload
      @settings = nil if params[:revision] != @package.revision
      render :edit, status: :unprocessable_content
    else
      index
      render :index, status: :unprocessable_content
    end
  end

  def index
    @packages = BoardExtension.order(:kind, :slug).to_a
    @installed = @packages.map(&:slug)
    @server_keys = Rubyboard::Addons.available_keys
    @waiting = @server_keys - Rubyboard::Addons.definitions.keys - @packages.filter_map(&:server_key)
    offered = @packages.select(&:offered?).map(&:preference_key)
    @chosen = Member.where(theme: offered).group(:theme).count
  end

  def edit
    raise BoardExtension::Invalid, t("extensions.missing_component") unless @package.valid_options?
  end

  def sample
    content = BoardExtension.sample(params[:slug])
    send_package content, BoardExtension.sample_filename(params[:slug])
  end

  def download
    raise ActiveRecord::RecordNotFound if @package.server?
    format, bytes = ExtensionPackage.download(@package)
    send_package bytes, "#{@package.slug}.#{format}"
  end

  def create
    if params[:start] == "theme"
      package = BoardExtension.start_theme!
      return redirect_to edit_admin_extension_path(package), status: :see_other
    end

    package = if params.key?(:addon)
      BoardExtension.install_addon!(params[:addon].to_s)
    elsif params.key?(:sample)
      BoardExtension.install!(BoardExtension.sample(params[:sample]))
    else
      BoardExtension.install!(ExtensionPackage.read_upload(params[:package]))
    end
    redirect_to library_location(package), notice: t("extensions.installed", name: package.name), status: :see_other
  end

  def configure
    raise ActiveRecord::RecordNotFound unless @package.valid_options?
    if (submitted = params[:extension_settings]).is_a?(ActionController::Parameters) && submitted.key?(:design)
      design = submitted[:design]
      unless @package.theme? && design.is_a?(ActionController::Parameters) &&
          (design.keys - ThemeDesign::CHOICES.keys).empty? && design.values.all?(String)
        raise BoardExtension::Invalid, t("design.unsupported")
      end
    end
    settings = params.expect(extension_settings: [:name, *ThemePalette::BASE, *ThemePalette::EXTRA,
      :hook, :heading, :text, :lines, :audience, { design: ThemeDesign::CHOICES.keys }]).to_h.stringify_keys
    settings["lines"] = Integer(settings["lines"].to_s, 10, exception: false) if settings.key?("lines")
    @settings = settings
    if (fields = ClubPluginEntries::FIELDS[@package.component]) && params.key?(:club_entries)
      settings["entries"] = club_entries(fields)
    end
    @package.configure!(settings: settings, artwork: artwork_files,
      remove: Array(params.permit(remove: [])[:remove]), revision: params[:revision])
    preview = params[:after_save] == "preview" && @package.theme? && !@package.live?
    destination = preview ? preview_admin_extension_path(@package) : edit_admin_extension_path(@package)
    redirect_to destination, notice: t("extensions.saved", name: @package.name), status: :see_other
  end

  def copy
    duplicate = @package.copy!
    notice = duplicate.chat? ? "extensions.copied_room" : "extensions.copied"
    redirect_to edit_admin_extension_path(duplicate), notice: t(notice), status: :see_other
  end

  def offer
    return head :bad_request unless %w[0 1].include?(params[:offer])
    @package.offer!(params[:offer] == "1", revision: params[:revision])
    key = @package.offered? ? "member_themes.enabled" : "member_themes.disabled"
    redirect_to library_location(@package), notice: t(key, name: @package.name), status: :see_other
  end

  def update
    return head :bad_request unless %w[0 1].include?(params[:active])
    @package.switch!(params[:active] == "1")
    key = @package.active? ? "extensions.activated" : "extensions.deactivated"
    redirect_to library_location(@package), notice: t(key, name: @package.name), status: :see_other
  end

  def destroy
    @package.remove!
    redirect_to admin_extensions_path, notice: t("extensions.removed"), status: :see_other
  end

  private

  def library_location(package)
    anchor = ActionView::RecordIdentifier.dom_id(package) if params[:locate] == "1" || action_name == "offer"
    admin_extensions_path(anchor: anchor)
  end

  def club_entries(fields)
    rows = params[:club_entries]
    slots = (0...ClubPluginEntries::LIMIT).map(&:to_s)
    unless rows.is_a?(ActionController::Parameters) && (rows.keys - slots).empty?
      raise BoardExtension::Invalid, t("club_plugins.errors.fields")
    end

    allowed = fields.keys + ["remove"]
    rows.keys.sort.filter_map do |slot|
      row = rows[slot]
      unless row.is_a?(ActionController::Parameters) && (row.keys - allowed).empty? &&
          row.values.all? { |value| value.is_a?(String) }
        raise BoardExtension::Invalid, t("club_plugins.errors.fields")
      end
      next if row["remove"] == "1"

      entry = fields.keys.index_with do |field|
        value = row.fetch(field, "")
        value = value.gsub("\r\n", "\n") if field == "answer"
        value.strip
      end
      entry if entry.values.any?(&:present?)
    end
  end

  def load_package
    @package = BoardExtension.find(params[:id])
  end

  def send_package(bytes, filename)
    type = filename.end_with?(".zip") ? "application/zip" : "application/json"
    send_data bytes, filename: filename, type: type, disposition: "attachment"
  end

  def artwork_files
    return {} unless params[:artwork]
    files = params.expect(artwork: ThemeImage::SLOTS)
    unless files.values.all? { |file| file.is_a?(ActionDispatch::Http::UploadedFile) } &&
        files.values.sum(&:size) <= BoardExtension::MAX_SIZE
      raise BoardExtension::Invalid, t("extensions.image_limit")
    end
    files.to_h.transform_values { |file| ExtensionPackage.read_upload(file) }
  end
end
