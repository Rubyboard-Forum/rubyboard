class TopicPrefixesController < ApplicationController
  before_action :require_staff
  before_action :load_forum

  def index
    @prefixes = @forum.topic_prefixes.order(:retired).listed
    @uses = TopicLabel.where(topic_prefix_id: @forum.topic_prefixes.select(:id)).group(:topic_prefix_id).count
    @new_prefix ||= @forum.topic_prefixes.build
  end

  def create
    save(nil)
  end

  def update
    save(params[:id])
  end

  private

  def load_forum
    @forum = Forum.visible_to(current_member).find(params[:forum_id])
  end

  def save(id)
    @forum.with_lock do
      access = ForumWrite.check!(current_member, @forum.id, :moderate)
      raise ForumWrite::Forbidden unless access.owner?
      fields = params.expect(topic_prefix: %i[name tone position staff_only retired lock_version])
      if id
        prefix = @forum.topic_prefixes.find(id)
        raise TopicLabel::Changed unless fields[:lock_version].to_s == prefix.lock_version.to_s
        prefix.update!(fields.except(:lock_version))
      else
        @new_prefix = @forum.topic_prefixes.build(fields.except(:lock_version, :retired))
        @new_prefix.save!
      end
    end
    redirect_to forum_topic_prefixes_path(@forum), status: :see_other, notice: t("prefixes.saved")
  rescue ActiveRecord::RecordInvalid => error
    @editing = error.record if id
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    index
    render :index, status: :unprocessable_content
  rescue TopicLabel::Changed, ActiveRecord::StaleObjectError, ActiveRecord::RecordNotUnique
    redirect_to forum_topic_prefixes_path(@forum), status: :see_other, alert: t("prefixes.changed")
  end
end
