module FollowingHelper
  def unread_alert_count
    @unread_alert_count ||= Alert.visible_to(current_member).unread.count
  end
end
