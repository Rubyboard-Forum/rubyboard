class Admin::ArchiveIdentitiesController < Admin::BaseController
  rate_limit to: 10, within: 10.minutes, only: :update, by: -> { current_member.id }
  rescue_from ArchiveIdentity::Unavailable do
    redirect_to admin_archive_identities_path, status: :see_other,
      alert: t("archive_accounts.claim_unavailable")
  end

  def index
    originals = ImportReference.where(kind: %w[author claimed_author])
    @sources = originals.distinct.order(:source).pluck(:source)
    @auditable_sources = ImportReference.where(kind: "forum").distinct.pluck(:source).to_set
    @source = params[:source].is_a?(String) ? params[:source].strip : nil
    @original_id = params[:original_id].is_a?(String) ? params[:original_id].strip : nil
    @standing_review = params[:standing_review] == "1"
    if !valid_source? || !valid_original_id?
      flash.now[:alert] = t("archive_accounts.invalid_lookup")
      set_pagination(0, per_page: 20)
      @records, @references, @holds = [], {}, {}
      return render :index, status: :unprocessable_content
    end

    # An exact old account number can also find a previously claimed or
    # anonymous identity. Neither is offered a new claim code.
    records = (@original_id.present? ? ArchiveIdentity.all : ArchiveIdentity.pending).includes(:reviewer, member: :groups)
    originals = originals.where(source: @source) if @source.present?
    originals = originals.where(original_id: @original_id.to_i) if @original_id.present?
    records = records.where(member_id: originals.select(:local_id)) if @source.present? || @original_id.present?
    if params[:handle].present?
      @handle = params[:handle].to_s.first(80).strip
      matches = Member.where("lower(name) = ?", @handle.downcase).select(:id)
      original = originals.where("lower(original_name) = ?", @handle.downcase).select(:local_id)
      records = records.where(member_id: matches).or(records.where(member_id: original))
    end
    records = records.merge(ArchiveIdentity.standing_review) if @standing_review
    set_pagination(records.count, per_page: 20)
    @records = records.order(:id).offset(@offset).limit(20).to_a
    @references = originals.where(local_id: @records.map(&:member_id)).index_by(&:local_id)
    @holds = ArchiveIdentity.claim_holds_for(@records)
  end

  def update
    raise ArchiveIdentity::Unavailable unless params[:proof] == "1" && params[:standing] == "1"
    @identity = ArchiveIdentity.pending.find(params[:id])
    @code = @identity.issue!(current_member, submitted_secret(:current_password))
    render :issued
  end

  def destroy
    ArchiveIdentity.pending.find(params[:id]).cancel!
    redirect_to admin_archive_identities_path, status: :see_other, notice: t("archive_accounts.cancelled")
  end

  private

  def valid_source?
    return true if !params.key?(:source) || @source == ""
    @source && /\A[a-z0-9][a-z0-9_-]{0,39}\z/.match?(@source) && @sources.include?(@source)
  end

  def valid_original_id?
    return true if !params.key?(:original_id) || @original_id == ""
    @original_id && /\A[1-9]\d{0,18}\z/.match?(@original_id) && @original_id.to_i <= 2**63 - 1
  end
end
