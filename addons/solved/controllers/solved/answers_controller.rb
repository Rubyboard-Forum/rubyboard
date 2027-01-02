module Solved
  class AnswersController < ApplicationController
    before_action :require_member

    def update
      choose(params[:post_id].to_s)
    end

    def destroy
      choose(nil)
    end

    private

    def choose(post_id)
      topic = Topic.visible_to(current_member).find(params[:topic_id])
      Answers.new(@addon).change!(topic, current_member, previous: params[:previous].to_s, post_id: post_id)
      redirect_to post_path(post_id || params[:previous]), status: :see_other,
        notice: t(post_id ? "solved.chosen" : "solved.cleared")
    rescue Answers::Changed
      redirect_to topic, alert: t("solved.changed"), status: :see_other
    end
  end
end
