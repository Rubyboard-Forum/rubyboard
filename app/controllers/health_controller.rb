class HealthController < ApplicationController
  def show
    BoardSetting.limit(1).pick(:id)
    head :ok
  rescue ActiveRecord::ActiveRecordError
    head :service_unavailable
  end
end
