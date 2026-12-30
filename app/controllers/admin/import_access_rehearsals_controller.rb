class Admin::ImportAccessRehearsalsController < Admin::BaseController
  before_action :load_source

  def show
    Forum.transaction do
      @plan = ImportedGroupAccessRehearsal.new(@source)
      set_pagination(@plan.entries.size, per_page: ImportedGroupAccessRehearsal::LIMIT)
      @entries = @plan.entries.slice(@offset, ImportedGroupAccessRehearsal::LIMIT)
    end
  end

  def preview
    Forum.transaction do
      @plan = ImportedGroupAccessRehearsal.new(@source)
      @entries = @plan.selection(params[:forums])
      @page = Pagination.new(@plan.entries.size, per_page: ImportedGroupAccessRehearsal::LIMIT, requested: params[:page]).page
      @approval = @plan.token(current_member, @entries, page: @page)
    end
  rescue ImportedGroupAccessRehearsal::Conflict => error
    redirect_to admin_import_access_rehearsal_path(@source), status: :see_other, alert: error.message
  end

  def create
    count, page = ImportedGroupAccessRehearsal.apply!(source: @source, actor: current_member,
      approval: params[:approval], confirmed: params[:confirmed])
    redirect_to admin_import_access_rehearsal_path(@source, page: page), status: :see_other,
      notice: t("access_rehearsal.applied", count: count)
  rescue ImportedGroupAccessRehearsal::Conflict => error
    redirect_to admin_import_access_rehearsal_path(@source), status: :see_other, alert: error.message
  end

  private

  def load_source
    @source = request.path_parameters.fetch(:source)
    raise ActiveRecord::RecordNotFound unless /\A[a-z0-9][a-z0-9_-]{0,39}\z/.match?(@source) && ImportReference.exists?(source: @source, kind: "forum")
    response.headers["Cache-Control"] = "private, no-store"
  end
end
