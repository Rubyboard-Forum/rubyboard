class Admin::ReportReasonsController < Admin::BaseController
  include ReportReasonEditor

  PER_PAGE = 20

  def index
    set_pagination(ReportReason.count, per_page: PER_PAGE)
    @reasons = ReportReason.ordered.offset(@offset).limit(PER_PAGE)
    @has_imports = ImportedReasonRecord.definitions.exists?
  end

  def new
    @reason = ReportReason.new
    render :edit
  end

  def create
    @reason = ReportReason.new(reason_attributes)
    write_reason { @reason.save! }
    saved
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    invalid_reason(:edit)
  end

  def edit
    @reason = ReportReason.find(params[:id])
  end

  def update
    attributes = reason_attributes
    write_reason do
      @reason = ReportReason.lock.find(params[:id])
      unless params.dig(:report_reason, :lock_version) == @reason.lock_version.to_s
        raise ActiveRecord::StaleObjectError.new(@reason, "update")
      end
      @reason.update!(attributes)
    end
    saved
  rescue ActiveRecord::StaleObjectError
    @reason.reload
    flash.now[:alert] = t("admin_reasons.changed")
    render :edit, status: :conflict
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    invalid_reason(:edit)
  end

  private

  def saved
    # Return to the new position, even if a reorder moved this row to a different page.
    before = ReportReason.where("position < ? OR (position = ? AND id < ?)", @reason.position, @reason.position, @reason.id).count
    page = before / PER_PAGE + 1
    redirect_to admin_report_reasons_path(page: (page if page > 1), anchor: "report_reason_#{@reason.id}"),
      notice: t("admin_reasons.saved"), status: :see_other
  end
end
