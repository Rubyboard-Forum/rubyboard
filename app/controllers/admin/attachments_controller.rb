class Admin::AttachmentsController < Admin::BaseController
  include AttachmentDownload

  def index
    @released = params[:filter] == "released"
    @hidden = params[:filter] == "hidden"
    files = PostAttachment.where(post_id: Post.select(:id))
    hidden = PostAttachment.where(post_id: Post.removed.select(:id))
    @held_count = files.held.count
    @released_count = files.released.count
    @hidden_count = hidden.count
    @policy = AttachmentReviewPolicy.new
    @guests = ForumAccess.new(nil)
    if @hidden
      scope, count = hidden, @hidden_count
    elsif @released
      scope, count = files.released, @released_count
    else
      scope, count = files.held, @held_count
    end
    set_pagination(count, per_page: 20)
    @attachments = scope.metadata.order(:id).offset(@offset).limit(20).to_a
    @posts = Post.with_removed.where(id: @attachments.map(&:post_id)).preload(topic: :forum).index_by(&:id)
  end

  def inspect_file
    file = PostAttachment.find(params[:id])
    send_attachment(file, inspection: true)
  end

  def update
    raise ActiveRecord::RecordNotFound unless %w[release hold].include?(params[:decision])
    release = params[:decision] == "release"
    if release && params[:verified] != "1"
      return redirect_to queue_path, status: :see_other, alert: "Check the file and its intended audience before release."
    end

    file = PostAttachment.find(params[:id])
    file.review!(current_member, token: params[:review], release: release)
    filter = params[:filter] == "hidden" ? "hidden" : ("released" unless release)
    redirect_to queue_path(filter),
      status: :see_other, notice: release ? "File available to readers of that post." : "File returned to review."
  rescue ActiveRecord::StaleObjectError
    redirect_to queue_path, status: :see_other, alert: "Review expired, or the file, post or permissions changed. Check again."
  rescue PostAttachment::ActiveFile => error
    redirect_to queue_path, status: :see_other, alert: error.message
  rescue BoardMove::Invalid
    redirect_to queue_path, status: :see_other, alert: "The stored file failed verification. Check the original backup."
  end

  def destroy
    if params[:confirmed] != "1"
      return redirect_to queue_path, status: :see_other, alert: "Confirm that you want to permanently discard the held file."
    end

    file = PostAttachment.find(params[:id])
    file.discard!(current_member, token: params[:discard_review], reason: params[:reason])
    redirect_to queue_path, status: :see_other, notice: "Held file permanently discarded."
  rescue ActiveRecord::StaleObjectError
    redirect_to queue_path, status: :see_other, alert: "Discard confirmation expired, or the file, post or permissions changed. Check again."
  rescue PostAttachment::InvalidDiscard => error
    redirect_to queue_path, status: :see_other, alert: error.message
  end

  private

  def queue_path(filter = params[:filter])
    admin_attachments_path(filter: (%w[released hidden].include?(filter) ? filter : nil), page: params[:page].presence)
  end
end
