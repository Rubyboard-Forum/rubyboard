module AttachmentDownload
  extend ActiveSupport::Concern
  include FileDownloadCounting

  private

  def send_attachment(attachment, inspection: false, count_scope: nil)
    # Never trust a source file's extension, media type or display name.
    response.headers["Cache-Control"] = "private, no-store"
    response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Content-Security-Policy"] = "sandbox; default-src 'none'"
    prefix = inspection ? "unverified" : "attachment"
    send_data attachment.verified_bytes, filename: "#{prefix}-#{attachment.id}.bin",
      type: "application/octet-stream", disposition: "attachment"
    record_file_download(count_scope.where(id: attachment.id)) if count_scope && !inspection
  rescue BoardMove::Invalid
    head :not_found
  end
end
