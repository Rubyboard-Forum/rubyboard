module AddonsHelper
  def addon_slot(name, **locals)
    return unless addon_page? && Rubyboard::Addons.definitions.any?
    safe_join(active_plugins.filter_map do |plugin|
      partial = plugin.server_addon&.slots&.fetch(name, nil)
      render partial, **locals, plugin: plugin if partial
    end)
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
