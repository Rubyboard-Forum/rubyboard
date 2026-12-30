class DraftsController < ApplicationController
  include AttachmentDownload
  before_action :require_member
  before_action :prepare_drafts

  def index
    set_pagination(@visible.count, per_page: 15)
    @drafts = @visible.preload(:destination).order(updated_at: :desc, id: :desc).limit(15).offset(@offset)
    @original_files = DraftFile.released.where(draft_id: @drafts.map(&:id)).group(:draft_id).count
  end

  def show
    @draft = @visible.originals.find(params[:id])
    @target = @draft.destination
    @working = @visible.working.find_by(destination: @target)
    @files = @draft.draft_files.released.metadata.order(:id).filter_map do |file|
      file.slice(:id, :name, :byte_size)
    rescue ActiveRecord::Encryption::Errors::Base
      @file_unavailable = true
      nil
    end
  end

  def download
    scope = DraftFile.released.where(draft_id: @visible.originals.where(id: params[:id]).select(:id))
    file = scope.find(params[:file_id])
    send_attachment(file, count_scope: scope)
  end

  def resume
    original = @visible.originals.find(params[:id])
    copy = original.copy_for_editing!(current_member, params[:draft_version])
    path = copy.destination_type == "Topic" ? topic_path(copy.destination_id, anchor: "reply") : new_forum_topic_path(copy.destination_id)
    redirect_to path, notice: t("post_drafts.copied"), status: :see_other
  rescue Composition::Conflict, ActiveRecord::RecordNotUnique
    redirect_to drafts_path, alert: t("post_drafts.conflict"), status: :see_other
  end

  def destroy
    Draft.transaction do
      draft = @visible.lock.find(params[:id])
      return redirect_to drafts_path, alert: t("post_drafts.conflict"), status: :see_other unless draft.version == params[:draft_version]
      draft.destroy!
    end
    redirect_to drafts_path, notice: t("post_drafts.discarded"), status: :see_other
  end

  private

  def prepare_drafts
    response.headers["Cache-Control"] = "no-store"
    @visible = Draft.visible_to(current_member)
  end
end
