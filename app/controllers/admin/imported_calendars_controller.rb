class Admin::ImportedCalendarsController < Admin::BaseController
  PER_PAGE = 25

  def show
    @source = params.fetch(:source)
    archive = ImportedCalendarRecord.where(source: @source)
    # Catalogs can reuse original IDs. Select a single snapshot, and never
    # load individual events, calendar names or policy fields for review.
    @catalogs = archive.group(:catalog, :engine).count.keys.sort
    selected = params.key?(:catalog) ? @catalogs.assoc(params[:catalog]) : @catalogs.first
    raise ActiveRecord::RecordNotFound unless selected
    @catalog, @engine = selected

    @has_audit = ImportReference.exists?(source: @source, kind: "forum")
    records = archive.where(catalog: @catalog, engine: @engine)
    @counts = records.group(:kind).count
    @status = calendar_status(records)
    set_pagination(@counts.fetch("holiday", 0), per_page: PER_PAGE)
    @holidays = records.where(kind: "holiday").order(:origin_id).offset(@offset).limit(PER_PAGE).to_a
  end

  private

  def calendar_status(records)
    # SMF also stores display preferences. Only its explicit enable flag
    # (or the MyBB equivalent) can establish the archived calendar state.
    limit = @engine == "mybb18" ? 1 : BoardMove::CalendarRecord::SMF_SETTINGS.size
    return "unknown" unless @counts.fetch("setting", 0).between?(1, limit)

    flags = records.where(kind: "setting").limit(limit).filter_map do |record|
      fields = record.fields
      fields["value"] if fields["variable"] == "cal_enabled" || fields["name"] == "enablecalendar"
    end
    return "unknown" unless flags.one?

    { "1" => "enabled", "0" => "disabled" }.fetch(flags.first, "unknown")
  end
end
