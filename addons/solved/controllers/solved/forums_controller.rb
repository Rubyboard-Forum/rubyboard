module Solved
  class ForumsController < ApplicationController
    before_action :require_staff

    def index
      @forums = Forum.visible_to(current_member).includes(:category).order(:category_id, :position, :id)
      @enabled = Answers.new(@addon).forums.pluck(:forum_id).to_set
    end

    def update
      return head :bad_request unless %w[0 1].include?(params[:enabled])
      forum = Forum.visible_to(current_member).find(params[:forum_id])
      Answers.new(@addon).configure!(forum, current_member, params[:enabled] == "1")
      location = params[:back] == "forum" ? edit_forum_path(forum) : addon_solved_forums_path(anchor: "forum-#{forum.id}")
      redirect_to location, notice: t("solved.updated", forum: forum.name), status: :see_other
    end
  end
end
