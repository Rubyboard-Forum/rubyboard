class Admin::SectionRemovalsController < Admin::BaseController
  before_action :load_section

  def show
    @blocker = @section.blocker
    @confirmation = @section.confirmation(current_member) unless @blocker
  end

  def destroy
    reason = @section.remove(actor: current_member, name: params[:name], token: params[:confirmation])
    if reason
      @record.reload
      show
      flash.now[:alert] = t("structure.reasons.#{reason}") unless @blocker
      render :show, status: reason == :name ? :unprocessable_content : :conflict
    else
      redirect_to administration_path, notice: t("structure.removed", name: @record.name), status: :see_other
    end
  end

  private

  def load_section
    path = request.path_parameters
    if path[:forum_id]
      @record = Forum.find(path[:forum_id])
      @action = admin_forum_removal_path(@record)
      @back = edit_forum_path(@record)
      @title = t("structure.remove_forum")
    else
      @record = Category.find(path.fetch(:category_id))
      @action = admin_category_removal_path(@record)
      @back = administration_path(anchor: helpers.dom_id(@record))
      @title = t("structure.remove_category")
    end
    @section = UnusedSection.new(@record)
  end
end
