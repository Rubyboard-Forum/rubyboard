class Admin::ExtensionReplacementsController < Admin::BaseController
  before_action :load_package

  def show
  end

  def create
    @change = ExtensionReplacement.new(@package, ExtensionPackage.read_upload(params[:package]))
    if params.key?(:confirmation)
      @change.apply!(current_member, params[:confirmation])
      redirect_to edit_admin_extension_path(@package), status: :see_other,
        notice: t("replacement.installed", name: @package.name)
    else
      @confirmation = @change.confirmation(current_member)
      render :show
    end
  rescue BoardExtension::Invalid => error
    @change = nil
    @problem = error.message
    render :show, status: :unprocessable_content
  end

  private

  def load_package
    @package = BoardExtension.find(params[:extension_id])
    raise ActiveRecord::RecordNotFound if @package.server?
    if @package.live?
      reason = @package.offered? ? "member_themes.active" : "replacement.active"
      redirect_to admin_extensions_path, status: :see_other, alert: t(reason)
    end
  end
end
