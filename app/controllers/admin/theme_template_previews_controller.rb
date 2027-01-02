# Reuse the board's normal access, photo and post loading rules. Only this inert
# view may be framed by the template editor. No public page changes its policy.
class Admin::ThemeTemplatePreviewsController < TopicsController
  include BoardOverview
  before_action :require_staff
  content_security_policy do |policy|
    policy.frame_ancestors :self
    policy.frame_src :none
    policy.form_action :none
    policy.script_src :none
  end

  def sample
    theme = BoardExtension.themes.find(params[:extension_id])
    editor = ThemeTemplateEditor.new(theme, params[:id])
    text = request.post? ? params[:source] : editor.source
    @template_drafts = { editor.part => ThemeTemplate.new(editor.part, text).source }
    @board_skin = @preview_extension = theme
    response.set_header("Cache-Control", "private, no-store")

    if editor.part == "index"
      load_board_index
      render "boards/show"
    else
      load_discussion
    end
  rescue BoardExtension::Invalid => error
    render plain: error.message, status: :unprocessable_content
  end

  private

  def load_discussion
    topics = Topic.visible_to(current_member)
    @topic = case params[:topic]
    when nil, "" then topics.recent.first
    when "example" then nil
    else
      raise ActiveRecord::RecordNotFound unless params[:topic].is_a?(String)
      topics.find(params[:topic])
    end
    return render(:example) unless @topic

    @forum = @topic.forum
    load_posts
    prepare_reply
    render :discussion
  end
end
