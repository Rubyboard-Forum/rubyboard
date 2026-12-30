class Admin::ImportedSmileysController < Admin::BaseController
  before_action :load_archive
  rate_limit to: 8, within: 10.minutes, only: :download, by: -> { current_member.id }

  def index
    @kind = params[:kind]
    if @kind && !BoardMove::SmileyRecord::KINDS.include?(@kind)
      raise ActiveRecord::RecordNotFound
    end
    counts = @archive.group(:kind).count
    @totals = { nil => counts.values.sum }
    BoardMove::SmileyRecord::KINDS.each { |kind| @totals[kind] = counts.fetch(kind, 0) }
    @has_audit = ImportReference.exists?(kind: "forum", source: @source)
    @has_artwork = ForumArtwork.exists?(source: @source)
    @filters = { catalog: @catalog, kind: @kind }.compact
    matches = @kind ? @archive.where(kind: @kind) : @archive
    set_pagination(matches.count, per_page: 15)
    @records = matches.order(:kind, :origin_id).offset(@offset).limit(15)
  end

  def download
    sequence = BoardMove::SmileyRecord::Sequence.new
    file = Tempfile.create("rubyboard-smileys", binmode: true)
    File.unlink(file.path)
    @archive.find_each(batch_size: 40, cursor: %i[kind origin_id id]) do |entry|
      row = entry.transfer_row
      sequence.accept(row)
      file.puts(JSON.generate(row))
    end
    sequence.finish!
    file.rewind
    send_file_headers!(filename: "rubyboard-smileys-#{@catalog}.jsonl", type: "application/octet-stream", disposition: "attachment")
    response.headers["Content-Length"] = file.size.to_s
    self.response_body = PrivateDownload.new(file)
  rescue StandardError
    file&.close
    raise
  end

  private

  def load_archive
    response.headers["Cache-Control"] = "private, no-store"
    @source = params.fetch(:source)
    scope = ImportedSmileyRecord.where(source: @source)
    catalogs = scope.distinct.order(:catalog).pluck(:catalog, :engine).to_h
    @catalog = params.fetch(:catalog) { catalogs.keys.first }
    raise ActiveRecord::RecordNotFound unless catalogs.key?(@catalog)

    @archive = scope.where(catalog: @catalog)
    @engine = BoardMove::Guide::PROFILES.fetch(catalogs.fetch(@catalog))
    @catalogs = catalogs.map do |id, engine|
      ["#{BoardMove::Guide::PROFILES.fetch(engine)} · #{id.first(12)}", id]
    end
  end
end
