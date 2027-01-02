class TopicLabelsController < ApplicationController
  before_action :require_member

  def edit
    @topic = Topic.visible_to(current_member).find(params[:topic_id])
    @forum = @topic.forum
    @label = TopicLabel.find_by(topic: @topic)
    @prefixes = TopicPrefix.available(@forum, forum_access)
    forbidden if board_config.read_only? || !TopicLabel.editable?(@topic, current_member, forum_access, @label&.topic_prefix)
  end

  def update
    topic = Topic.visible_to(current_member).find(params[:topic_id])
    return head :bad_request unless params[:prefix].is_a?(String)
    TopicLabel.change!(topic, current_member, previous: params[:previous].to_s, id: params[:prefix])
    redirect_to topic, status: :see_other, notice: t("prefixes.saved")
  rescue TopicLabel::Changed
    redirect_to edit_topic_label_path(topic), status: :see_other, alert: t("prefixes.changed")
  end
end
