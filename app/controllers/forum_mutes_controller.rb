class ForumMutesController < ApplicationController
  before_action :require_member

  def update
    with_readable_forum { |forum| ForumMute.find_or_create_by!(forum: forum, member: current_member) }
    redirect_to @forum, status: :see_other,
      notice: "Forum muted. Its topics stay out of New posts and subscription and watch alerts are paused. Mentions still come through."
  end

  def destroy
    with_readable_forum { |forum| ForumMute.where(forum: forum, member: current_member).delete_all }
    redirect_to @forum, status: :see_other, notice: "Forum unmuted."
  end

  private

  def with_readable_forum
    Forum.transaction do
      @forum = Forum.visible_to(current_member).lock.find(params[:forum_id])
      ForumWrite.check!(current_member, @forum.id, :read)
      yield @forum
    end
  end
end
