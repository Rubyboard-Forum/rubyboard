module AddonsHelper
  # A list of fifty topics should cost the same number of extension queries
  # as a list of five. Each plugin gets only its own prepared data.
  def prepare_addons(page, **locals)
    return {} unless addon_page? && Rubyboard::Addons.definitions.any?
    active_plugins.each_with_object({}) do |plugin, data|
      block = plugin.server_addon&.preparations&.fetch(page, nil)
      data[plugin.id] = block.call(**locals, plugin: plugin, member: current_member) if block
    end
  end

  def addon_slot(name, prepared: {}, **locals)
    return unless addon_page? && Rubyboard::Addons.definitions.any?
    safe_join(active_plugins.filter_map do |plugin|
      partial = plugin.server_addon&.slots&.fetch(name, nil)
      next unless partial
      values = prepared.key?(plugin.id) ? locals.merge(context: prepared[plugin.id]) : locals
      render partial, **values, plugin: plugin
    end)
  end

  def forum_list_path(**changes)
    forum_path(@forum, **(@topic_filters || {}).merge(changes).compact_blank)
  end

  def addon_assets
    return unless addon_page? && Rubyboard::Addons.definitions.any?
    addons = [board_skin, *active_plugins].compact.filter_map(&:server_addon)
    safe_join(addons.flat_map do |addon|
      style = addon.asset("style.css")
      script = addon.asset("main.js")
      [(stylesheet_link_tag(style) if style), (javascript_include_tag(script, defer: true) if script)].compact
    end)
  end
end
