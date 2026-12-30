module Admin::TransfersHelper
  def move_copy_review_path(key, copy)
    case key
    when "activity" then admin_imported_activity_path(copy.source, catalog: copy.catalog)
    when "holidays" then admin_imported_calendar_path(copy.source, catalog: copy.catalog)
    when "help" then admin_imported_help_path(copy.source, catalog: copy.catalog)
    when "notices" then admin_imported_notices_path(copy.source, catalog: copy.catalog)
    end
  end
end
