Rubyboard::Addons.register("solved") do |addon|
  addon.slot :forum_settings, "solved/forum_settings"
  addon.slot :forum_tools, "solved/filter"
  addon.slot :topic_marker, "solved/marker"
  addon.slot :topic_tools, "solved/answer"
  addon.slot :post_actions, "solved/choose"

  addon.prepare :topic_list do |plugin:, topics:, member:|
    Solved::Answers.new(plugin).visible(member).where(topic_id: topics.map(&:id)).pluck(:topic_id, :post_id).to_h
  end
  addon.prepare :discussion do |plugin:, topic:, posts:, member:|
    Solved::Answers.new(plugin).discussion(topic, member)
  end
  addon.filter_topics %w[open answered] do |plugin:, forum:, member:, value:|
    Solved::Answers.new(plugin).filter(forum, member, value)
  end
  addon.settings "/forums"
  addon.routes do |routes|
    routes.get "forums", to: "solved/forums#index", as: :forums
    routes.patch "forums/:forum_id", to: "solved/forums#update", as: :forum
    routes.put "topics/:topic_id/answer", to: "solved/answers#update", as: :answer
    routes.delete "topics/:topic_id/answer", to: "solved/answers#destroy"
  end
end
