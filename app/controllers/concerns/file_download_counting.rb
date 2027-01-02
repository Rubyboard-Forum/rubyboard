require "openssl"

module FileDownloadCounting
  extend ActiveSupport::Concern

  MAX_DOWNLOADS = 2**63 - 1
  AUTOMATED = /bot\b|crawler|spider|slurp|bingpreview|facebookexternalhit|meta-external|linkpreview|whatsapp|curl\/|wget\/|python-requests|go-http-client/i

  private

  def record_file_download(scope, id)
    return unless request.get? && response.status == 200 && !board_config.read_only?
    return unless response.headers["Content-Disposition"].to_s.start_with?("attachment")
    return unless reader_download?
    return unless Rails.cache.write(download_key(scope.klass, id), true, expires_in: 1.minute, unless_exist: true)

    # Keep the visibility scope. An increment must not bump the post or
    # invalidate a moderation decision based on the attachment version.
    scope.where(id: id).where("download_count < ?", MAX_DOWNLOADS).update_all("download_count = download_count + 1")
  rescue ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished => error
    Rails.logger.warn("Skipped file counter (#{error.class})")
  end

  def reader_download?
    return false if request.head? || request.xhr? || params.key?(:theme_preview) || @preview_extension
    return false if request.user_agent.to_s.match?(AUTOMATED)
    return false if %w[Range If-Range If-None-Match If-Modified-Since].any? { |header| request.headers[header] }
    return false if %w[Sec-Purpose Purpose X-Purpose X-Moz].any? do |header|
      request.headers[header].to_s.match?(/prefetch|prerender|preview/i)
    end

    # Older browsers omit fetch metadata. A download link can target either
    # a document or an empty destination, unlike an embedded photo.
    [nil, "document", "empty"].include?(request.headers["Sec-Fetch-Dest"]) &&
      [nil, "navigate"].include?(request.headers["Sec-Fetch-Mode"]) &&
      [nil, "?1"].include?(request.headers["Sec-Fetch-User"])
  end

  def download_key(model, id)
    # No extra cookie. Only a file-specific fingerprint goes into the cache.
    viewer = request.session.id&.public_id || request.remote_ip
    key = Rails.application.key_generator.generate_key("post-file-download", 32)
    digest = OpenSSL::HMAC.hexdigest("SHA256", key, "#{model.name}:#{id}:#{viewer}")
    "file-download:#{digest}"
  end
end
