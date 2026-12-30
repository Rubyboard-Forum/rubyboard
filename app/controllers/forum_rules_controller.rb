class ForumRulesController < ApplicationController
  def show
    @forum = Forum.visible_to(current_member).find(params[:forum_id])
    rule = ForumRule.find_by!(forum_id: @forum.id)
    raise ActiveRecord::RecordNotFound unless rule.public?

    @presentation = rule.published_presentation
  end
end
