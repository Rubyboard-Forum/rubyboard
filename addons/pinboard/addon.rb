Rubyboard::Addons.register("pinboard") do |addon|
  addon.panel "pinboard/panel", locations: %w[before_forums after_forums], lines: 1..12
  addon.slot :forum_tools, "pinboard/forum_link"
  addon.routes do |routes|
    routes.get "/", to: "pinboard/topics#index", as: :topics
  end
end
