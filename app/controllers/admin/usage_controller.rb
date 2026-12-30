class Admin::UsageController < Admin::BaseController
  def show
    @usage = BoardUsage.new
    @latest = @usage.latest_snapshot
    @mail_limit = MailBudget.limit
    @mail_used = MailBudget.used if @mail_limit.positive?
  end
end
