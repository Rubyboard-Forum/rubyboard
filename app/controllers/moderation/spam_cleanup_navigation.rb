module Moderation::SpamCleanupNavigation
  private

  def require_moderator
    forbidden if forum_access.ids_for(:moderate).empty? && !forum_access.owner?
  end

  def load_receipt_filters
    @receipt_filters = { page: cleanup_page(:page), posts_page: cleanup_page(:posts_page) }.compact
    load_log_return
    @receipt_filters.merge!(@log_return.context_params) if @log_return
  end

  def load_log_return
    @log_return = Moderation::LogFilters.from_context(params)
    @log_return_path = moderation_log_path(**@log_return.url_params) if @log_return
  end

  # A receipt can lead back to either list. Both lists recheck permissions
  # and clamp the page when the last item has been deleted.
  def cleanup_page(key)
    number = params[key].to_s
    number.to_i if /\A[1-9][0-9]{0,9}\z/.match?(number) && number.to_i > 1
  end
end
