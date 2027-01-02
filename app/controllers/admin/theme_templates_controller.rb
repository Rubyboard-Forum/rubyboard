class Admin::ThemeTemplatesController < Admin::BaseController
  before_action :load_editor
  content_security_policy { |policy| policy.frame_src :self }

  def show
    @source = @editor.source
    load_comparison
  end

  def update
    @source = params[:source]
    @editor.save!(@source, revision: params[:revision])
    finish(:saved)
  end

  def destroy
    @editor.revert!(revision: params[:revision])
    finish(:reverted)
  end

  def restore
    @editor.restore!(params[:version], revision: params[:revision])
    finish(:restored)
  end

  def child
    @child_name = params[:child_name].strip if params[:child_name].is_a?(String)
    if params.key?(:child_name) && !BoardExtension.valid_label?(@child_name, 50)
      raise BoardExtension::Invalid, t("templates.errors.name")
    end
    copy = @package.copy!(as_child: true, label: @child_name)
    redirect_to admin_extension_template_path(copy, "index"), notice: t("templates.created"), status: :see_other
  end

  def detach
    @package.detach_templates!(revision: params[:revision])
    finish(:detached)
  end

  rescue_from BoardExtension::Invalid do |error|
    @package.reload
    @source = @editor.source unless @source.is_a?(String) && @source.bytesize <= ThemeTemplate::LIMIT
    load_comparison
    flash.now[:alert] = error.message
    render :show, status: :unprocessable_content
  end

  private

  def load_editor
    @package = BoardExtension.themes.find(params[:extension_id])
    @editor = ThemeTemplateEditor.new(@package, params[:id] || "index")
  end

  def load_comparison
    @parts = ThemeTemplate::DEFAULTS.keys.index_with { |part| ThemeTemplateEditor.new(@package, part) }
    @children = @package.template_children.order(:id).to_a unless @package.child_theme?
    @topics = Topic.visible_to(current_member).recent.limit(20).pluck(:title, :id) unless @editor.part == "index"
  end

  def finish(message)
    redirect_to admin_extension_template_path(@package, @editor.part), notice: t("templates.#{message}"), status: :see_other
  end
end
