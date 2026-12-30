class Moderation::SpamCleanupBatchesController < ApplicationController
  include Moderation::SpamCleanupNavigation

  before_action :require_member
  before_action :require_moderator
  before_action :load_receipt_filters, only: %i[show undo]

  def index
    scope = SpamCleanupBatch.visible_to(current_member)
    set_pagination(scope.count, per_page: 25)
    @batches = scope.order(id: :desc).preload(:actor, :member, :undone_by, :items).offset(@offset).limit(25)
  end

  def show
    @batch = SpamCleanupBatch.visible_to(current_member).preload(items: { moderation_event: :forum }).find(params[:id])
    @events = @batch.events
    posts = Post.removed.joins(:topic, :removal_event).where(removal_event_id: @events.map(&:id))
      .where("topics.forum_id = moderation_events.forum_id")
    posts = posts.where(topics: { board_pin: false }) unless forum_access.owner?
    @restorable_ids = posts.pluck(:removal_event_id).to_set
  end

  def undo
    batch = SpamCleanupBatch.visible_to(current_member).find(params[:id])
    reason = params[:reason].is_a?(String) ? params[:reason].strip : ""
    batch.undo!(current_member, reason)
    redirect_to spam_cleanup_batch_path(batch, **@receipt_filters), notice: t("spam_cleanup.restored_notice"), status: :see_other
  rescue SpamCleanupBatch::Changed, PostRemoval::Conflict
    redirect_to spam_cleanup_batch_path(batch, **@receipt_filters), alert: t("spam_cleanup.batch_changed"), status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    redirect_to spam_cleanup_batch_path(batch, **@receipt_filters), alert: error.record.errors.full_messages.to_sentence, status: :see_other
  end
end
