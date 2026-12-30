class Admin::ImportedHelpController < Admin::BaseController
  PER_PAGE = 10

  def index
    @source = params.fetch(:source)
    records = ImportedHelpRecord.where(source: @source)
    @catalog = params[:catalog]
    if @catalog
      raise ActiveRecord::RecordNotFound unless @catalog.is_a?(String) && /\A[a-f0-9]{32}\z/.match?(@catalog)
      records = records.where(catalog: @catalog)
    end
    @counts = records.group(:kind).count
    raise ActiveRecord::RecordNotFound if @counts.empty?

    @has_audit = ImportReference.exists?(source: @source, kind: "forum")

    @kind = params[:kind].presence
    raise ActiveRecord::RecordNotFound unless [nil, "section", "document"].include?(@kind)

    @original_id = params[:original_id].to_s.strip.presence
    if @original_id && (!/\A[1-9]\d{0,4}\z/.match?(@original_id) || @original_id.to_i > BoardMove::HelpRecord::MAX_ID)
      flash.now[:alert] = t("imported_help.invalid_id")
      @original_id = nil
      @items = []
      return render :index, status: :unprocessable_content
    end

    @filters = { catalog: @catalog, kind: @kind, original_id: @original_id }.compact
    matches = @kind ? records.where(kind: @kind) : records
    matches = matches.where(origin_id: @original_id) if @original_id
    set_pagination(matches.count, per_page: PER_PAGE)
    @items = matches.order(:catalog).in_order_of(:kind, %w[section document]).order(:origin_id)
                    .offset(@offset).limit(PER_PAGE).to_a
    @multiple = !@catalog && records.distinct.limit(2).pluck(:catalog).many?

    # A second catalog may reuse the same section numbers. Only look up
    # referenced keys for this page, leaving all other help text encrypted.
    parents = @items.filter_map { |item| [item.catalog, item.fields.fetch("sid")] if item.kind == "document" }.uniq
    @sections = records.where(kind: "section", [:catalog, :origin_id] => parents).pluck(:catalog, :origin_id).to_set if parents.any?
  end
end
