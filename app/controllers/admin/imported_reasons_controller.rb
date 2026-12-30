class Admin::ImportedReasonsController < Admin::BaseController
  include ReportReasonEditor

  PER_PAGE = 20
  before_action :load_archive

  def index
    @sources = ImportedReasonRecord.definitions.distinct.order(:source).pluck(:source)
    @has_audit = @source && ImportReference.exists?(kind: "forum", source: @source)
    set_pagination(@archive.count, per_page: PER_PAGE)
    @entries = @archive.order(:source, :catalog, :origin_id, :id).offset(@offset).limit(PER_PAGE).to_a
    @reasons = ReportReason.where(imported_reason_record_id: @entries.map(&:id)).index_by(&:imported_reason_record_id)
    @listing = @filters.merge(page: (@page if @page > 1)).compact
  end

  def show
    @entry = @archive.find(params[:id])
    @adopted = adopted_reason
    if @entry.post_option? && !@adopted
      @reason = ReportReason.new(label: @entry.suggested_label, require_details: @entry.requires_details?,
        position: @entry.position, enabled: false)
    end
  end

  def adopt
    write_reason do
      @entry = @archive.lock.find(params[:id])
      raise ActiveRecord::RecordNotFound unless @entry.post_option?
      @reason = ReportReason.new(reason_attributes)
      @reason.imported_reason_record = @entry
      unless params[:approved_id] == @entry.id.to_s
        @reason.errors.add(:base, t("admin_reasons.approval_required"))
        raise ActiveRecord::RecordInvalid, @reason
      end
      @reason.save!
    end
    redirect_to admin_imported_reason_path(@entry, @listing), notice: t("admin_reasons.saved"), status: :see_other
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
    @adopted = adopted_reason
    if @adopted
      flash.now[:alert] = t("admin_reasons.already_added")
      render :show, status: :conflict
    else
      invalid_reason(:show)
    end
  end

  private

  def load_archive
    @archive = ImportedReasonRecord.definitions
    if params.key?(:source)
      @source = params[:source]
      raise ActiveRecord::RecordNotFound unless @source.is_a?(String) && @archive.exists?(source: @source)
      @archive = @archive.where(source: @source)
    end
    @filters = { source: @source }.compact
    @listing = @filters.merge(page: params[:page].to_s[/\A[1-9]\d{0,8}\z/]).compact
  end

  def adopted_reason
    ReportReason.find_by(imported_reason_record_id: @entry.id)
  end
end
