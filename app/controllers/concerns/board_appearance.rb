module BoardAppearance
  extend ActiveSupport::Concern

  # Account recovery and the admin console must still work when a public
  # template breaks. Use the normal views for those controllers.
  PUBLIC_PAGES = %w[boards forums topics posts members].freeze

  included do
    helper_method :board_skin, :active_plugins, :addon_page?
    before_action :check_addon_route, if: -> { request.path_parameters[:rubyboard_addon] }
    before_action :apply_addon_theme, if: :render_addon_views?
  end

  private

  def board_skin
    return @board_skin if defined?(@board_skin)
    @board_skin = BoardExtension.skin_for(current_member, preview: @preview_extension)
  end

  def active_plugins
    @active_plugins ||= BoardExtension.enabled.plugins.order(:id).select { |room| room.visible_to?(current_member) }
  end

  def addon_page?
    PUBLIC_PAGES.include?(controller_path) || request.path_parameters[:rubyboard_addon].present?
  end

  def filter_addon_topics(scope)
    return scope if Rubyboard::Addons.definitions.empty?

    active_plugins.each do |plugin|
      addon = plugin.server_addon
      next unless addon&.topic_filter
      key = :"addon_#{addon.namespace}"
      value = params[key]
      next unless addon.filter_choices.include?(value)

      selected = addon.topic_filter.call(plugin: plugin, forum: @forum, member: current_member, value: value)
      next if selected.nil?

      # Intersect with the existing visibility scope. No filter can add rows.
      scope = scope.where(id: selected.reorder(nil).reselect(:id))
      @topic_filters[key] = value
    end
    scope
  end

  def check_addon_route
    key = request.path_parameters.fetch(:rubyboard_addon)
    @addon = active_plugins.find { |plugin| plugin.server_addon&.key == key }
    raise ActiveRecord::RecordNotFound unless @addon
  end

  def render_addon_views?
    Rubyboard::Addons.definitions.any? && addon_page? &&
      action_name != "preview" && params[:theme_preview].blank?
  end

  def apply_addon_theme
    addon = board_skin&.server_addon
    prepend_view_path addon.root.join("views") if addon
  end

  def preview_extension!(id)
    @preview_extension = BoardExtension.themes.find(id)
    raise ActiveRecord::RecordNotFound unless @preview_extension.valid_options?
    @board_skin = @preview_extension
    apply_addon_theme
  end
end
