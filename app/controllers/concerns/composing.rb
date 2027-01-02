module Composing
  extend ActiveSupport::Concern

  included do
    rate_limit to: 60, within: 1.minute, only: :create, scope: "publications", name: "publication_ip",
      if: -> { params[:intent].nil? || params[:intent] == "publish" },
      with: :publication_limit_reached
    rate_limit to: 20, within: 10.minutes, only: :create, scope: "post_images", name: "photo",
      by: -> { current_member.id },
      if: -> { current_member && params[:image].present? && [nil, "save", "publish"].include?(params[:intent]) },
      with: -> { @photo_throttled = true }
  end

  private

  def publication_limit_reached
    response.set_header("Retry-After", "60")
    render plain: I18n.t("spam_members.publication_wait"), status: :too_many_requests
  end

  def compose(destination)
    action = destination.is_a?(Forum) ? :create_topic : :reply
    return forbidden unless forum_access.allowed?(@forum, action)

    @composition = Composition.new(current_member, destination, params)
    unless PostMarkup::FORMATS.key?(@composition.markup) && @composition.body.length <= 10_000 && @composition.subject.length <= 120
      return head :unprocessable_content
    end
    if (poll = @composition.poll_fields)
      return head :unprocessable_content if poll.question.length > 160 || poll.options.length > 1200
    end
    if @photo_throttled
      response.set_header("Retry-After", "600")
      return composition_error(I18n.t("spam_members.photo_wait"), :too_many_requests)
    end
    return forbidden if @composition.photos.uploading? && !forum_access.allowed?(@forum, :edit)
    if !@composition.new_topic? && params.key?(:reply_to_id)
      unless @composition.select_reply(params[:reply_to_id])
        return composition_error(t("post_replies.unavailable"), :unprocessable_content)
      end
    end
    case params[:intent]
    when "insert_quotes", "clear_quotes"
      return head :bad_request if @composition.new_topic?
      @composition.finish_selection!(insert: params[:intent] == "insert_quotes")
      render "compositions/write"
    when "quotes"
      return head :bad_request unless request.format.json? && !@composition.new_topic?
      render json: { quotes: @composition.selected_quotes.map { |post| { id: post.id.to_s, source: Composition.quote(post) } } }
    when "preview"
      @preview = true
      render "compositions/write"
    when "save"
      original = @composition.body
      @composition.save!
      if request.format.json?
        payload = { version: @composition.version }
        payload[:body] = @composition.body if original != @composition.body
        if (photo = @composition.photos.added)
          payload[:photo] = { id: photo.id.to_s, url: helpers.draft_image_src(photo) }
        end
        render json: payload
      else
        redirect_to drafts_path, notice: t(@composition.saved? ? "ui.draft_saved_notice" : "ui.draft_cleared_notice"), status: :see_other
      end
    when "publish", nil
      publish_composition
    else
      head :bad_request
    end
  rescue PostImage::Invalid, BoardImage::Invalid => error
    composition_error(error.message, :unprocessable_content)
  rescue PostingPolicy::Flood => error
    response.set_header("Retry-After", "60")
    composition_error(error.message, :too_many_requests)
  rescue PostingPolicy::Blocked => error
    composition_error(error.message, :unprocessable_content)
  rescue Composition::Conflict, ActiveRecord::RecordNotUnique
    composition_error(t("ui.draft_changed_while_writing"), :conflict)
  rescue ActiveRecord::RecordInvalid => error
    composition_error(error.record.errors.full_messages.to_sentence, :unprocessable_content)
  end

  def publish_composition
    if @composition.photo?
      return forbidden unless forum_access.allowed?(@forum, :edit)
    end
    if (post = @composition.publish!)
      redirect_to @composition.new_topic? ? topic_path(post.topic_id) : helpers.post_link(post), status: :see_other
    elsif @composition.queued?
      redirect_to my_submissions_path, notice: I18n.t("spam_members.queued_post"), status: :see_other
    elsif (wait = @composition.slow_mode_wait)
      response.set_header("Retry-After", wait.to_s)
      message = I18n.t("spam_members.slow_mode_wait", count: wait)
      message += " " + I18n.t("spam_members.draft_saved") if @composition.saved?
      if request.format.json?
        render json: { error: message, version: @composition.version, retry_after: wait }, status: :too_many_requests
      else
        composition_error(message, :too_many_requests)
      end
    else
      redirect_to topic_path(@topic), alert: t("ui.topic_locked"), status: :see_other
    end
  end

  def composition_error(message, status)
    if request.format.json?
      render json: { error: message }, status: status
    else
      message += " " + I18n.t("spam_members.photo_not_saved") if @composition.photos.uploading?
      flash.now[:alert] = message
      render "compositions/write", status: status
    end
  end
end
