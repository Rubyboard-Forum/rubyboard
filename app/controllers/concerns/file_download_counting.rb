module FileDownloadCounting
  extend ActiveSupport::Concern

  MAX_DOWNLOADS = 2**63 - 1

  private

  def record_file_download(scope)
    return unless request.get? && response.status == 200 && !board_config.read_only?
    return if background_request?

    # Do not touch timestamps or optimistic-lock versions. A download must
    # neither bump a discussion nor invalidate a pending moderation decision.
    scope.where("download_count < ?", MAX_DOWNLOADS).update_all("download_count = download_count + 1")
  end
end
