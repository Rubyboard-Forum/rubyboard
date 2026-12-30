class Moderation::CenterController < ApplicationController
  before_action :require_member

  def show
    forum_ids = forum_access.ids_for(:moderate)
    return forbidden if forum_ids.empty? && !forum_access.owner?

    reports = Report.reviewable_by(current_member)
    @open_reports = waiting(reports.where(resolved_at: nil), Report.arel_table[:created_at])
    @available_reports = waiting(Report.actionable_reports_for(current_member), Report.arel_table[:created_at])
    @appeals = waiting(Report.actionable_appeals_for(current_member), ReportAppeal.arel_table[:created_at])
    pending = PostReview.queue_for(current_member)
    @first_posts = waiting(pending, PostReview.arel_table[:created_at])
    @flagged_posts = pending.where.not(spam_signal: nil).count
    @active_bans = [ForumBan.active.where(forum_id: forum_ids).count, nil]
    @events = ModerationEvent.visible_to(current_member)
    if forum_access.owner?
      @message_reports = waiting(MessageReport.reviewable_by(current_member).where(resolved_at: nil), MessageReport.arel_table[:created_at])
    end
    @forums = Forum.in_board_order.where(id: forum_ids)
  end

  private

  def waiting(scope, time_column)
    count, oldest = scope.pick(Arel.star.count, time_column.minimum)
    [count, ActiveRecord::Type::DateTime.new.deserialize(oldest)]
  end
end
