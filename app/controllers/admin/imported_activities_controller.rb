class Admin::ImportedActivitiesController < Admin::BaseController
  PER_PAGE = 25
  COLUMNS = {
    "daily" => BoardMove::ActivityRecord::DAILY,
    "totals" => BoardMove::ActivityRecord::TOTALS
  }.freeze

  before_action :load_archive
  rate_limit to: 8, within: 10.minutes, only: :download, by: -> { current_member.id }

  def show
    # Dates stay encrypted. The largest original ordinal is the last
    # observation in each catalog, independent of the order of import.
    last_keys = @archive.group(:catalog).maximum(:origin_id)
    @copies = last_keys.each_slice(100).flat_map do |keys|
      @archive.where([:catalog, :origin_id] => keys).to_a
    end.sort_by { |entry| [observation_key(entry), entry.id] }.reverse
    @selected = if params.key?(:catalog)
      @copies.find { |copy| copy.catalog == params[:catalog] }
    else
      @copies.first
    end
    raise ActiveRecord::RecordNotFound unless @selected

    @has_audit = ImportReference.exists?(source: @source, kind: "forum")
    @columns = COLUMNS.fetch(@selected.kind).drop(1)
    records = @archive.where(catalog: @selected.catalog)
    @count = records.count
    set_pagination(@count, per_page: PER_PAGE)
    @records = records.order(origin_id: :desc).offset(@offset).limit(PER_PAGE).to_a
  end

  def download
    records = @archive.where(catalog: params.fetch(:catalog))
    first = records.first!
    columns = COLUMNS.fetch(first.kind)
    file = Tempfile.create("rubyboard-statistics", binmode: true)
    File.unlink(file.path)
    file.write(columns.join(",") + "\r\n")
    records.find_each(batch_size: 200, cursor: %i[catalog source kind origin_id], order: %i[asc asc asc desc]) do |record|
      # Only hard-coded headers, unsigned integers and SQL date literals
      # enter the CSV. Validate again before writing any imported value.
      BoardMove::ActivityRecord.validate!(record.transfer_row)
      file.write(record.fields.fetch_values(*columns).join(",") + "\r\n")
    end
    file.rewind
    send_file_headers!(filename: "rubyboard-#{first.engine}-#{first.catalog}.csv", type: "text/csv", disposition: "attachment")
    response.headers["Content-Length"] = file.size.to_s
    response.headers["Cache-Control"] = "private, no-store"
    self.response_body = PrivateDownload.new(file)
  rescue StandardError
    file&.close
    raise
  end

  private

  def load_archive
    @source = params.fetch(:source)
    @archive = ImportedActivityRecord.where(source: @source)
  end

  def observation_key(entry)
    return entry.fields.fetch("date") if entry.kind == "daily"

    seconds = entry.fields.fetch("dateline")
    seconds.zero? ? "" : Time.at(seconds).utc.strftime("%F %T")
  end
end
