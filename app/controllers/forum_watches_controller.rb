class ForumWatchesController < ApplicationController
  before_action :require_member
  around_action :with_readable_forum

  def update
    ForumWatch.find_or_create_by!(member: current_member, forum: @forum)
    redirect_to @forum, status: :see_other, notice: I18n.t("ui.watch_started")
  end

  def destroy
    ForumWatch.where(member: current_member, forum: @forum).delete_all
    redirect_to @forum, status: :see_other, notice: I18n.t("ui.watch_removed")
  end

  private

  def with_readable_forum
    Forum.transaction do
      @forum = Forum.visible_to(current_member).lock.find(params[:forum_id])
      ForumWrite.check!(current_member, @forum.id, :read)
      yield
    end
  end
end
