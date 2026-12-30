class Admin::ImportedNoticesController < Admin::BaseController
  PER_PAGE = 8

  before_action :load_archive
  rate_limit to: 8, within: 10.minutes, only: :download, by: -> { current_member.id }

  def index
    if params.key?(:catalog)
      catalog = params[:catalog]
      raise ActiveRecord::RecordNotFound unless catalog.is_a?(String) && /\A[a-f0-9]{32}\z/.match?(catalog)
      @archive = @archive.where(catalog: catalog)
    end
    count = @archive.count
    raise ActiveRecord::RecordNotFound if count.zero?
    set_pagination(count, per_page: PER_PAGE)
    @notices = @archive.order(:catalog).offset(@offset).limit(PER_PAGE)
    @has_audit = ImportReference.exists?(kind: "forum", source: @source)
  end

  def download
    notice = @archive.find_by!(catalog: params.fetch(:catalog))
    file = Tempfile.create("rubyboard-contact", binmode: true)
    File.unlink(file.path)
    notice.write_text(file)
    file.rewind
    send_file_headers!(filename: "rubyboard-contact-#{notice.catalog}.txt", type: "text/plain; charset=utf-8", disposition: "attachment")
    response.headers["Content-Length"] = file.size.to_s
    self.response_body = PrivateDownload.new(file)
  rescue StandardError
    file&.close
    raise
  end

  private

  def load_archive
    @source = params.fetch(:source)
    @archive = ImportedNoticeRecord.notices.where(source: @source)
    response.headers["Cache-Control"] = "private, no-store"
  end
end
