class AlertsController < ApplicationController
  PAGE_SIZE = 30
  before_action :require_member

  def index
    @earlier = EarlierAlert.for_member(current_member).exists?
    scope = Alert.visible_to(current_member)
    @unread_only = params[:unread] == "1"
    scope = scope.unread if @unread_only
    set_pagination(scope.count, per_page: PAGE_SIZE)
    @alerts = scope.order(id: :desc).preload(post: %i[member topic])
      .offset(@offset).limit(PAGE_SIZE)
  end

  def earlier
    response.headers["Cache-Control"] = "private, no-store"
    scope = EarlierAlert.for_member(current_member)
    total = scope.count
    raise ActiveRecord::RecordNotFound if total.zero?
    set_pagination(total, per_page: 25)
    @earlier_alerts = scope.recent.offset(@offset).limit(25).map { |record| EarlierAlert.from(record) }
  end

  def read_all
    Alert.visible_to(current_member).unread.update_all(read_at: Time.current)
    redirect_to alerts_path, status: :see_other, notice: I18n.t("ui.alerts_read")
  end
end
