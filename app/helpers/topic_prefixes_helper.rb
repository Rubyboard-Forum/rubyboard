module TopicPrefixesHelper
  def topic_prefix(prefix)
    return unless prefix
    tag.span(prefix.name, class: "topic-prefix prefix-#{prefix.tone}")
  end

  def topic_prefix_options(prefixes, selected = nil)
    choices = prefixes.map { |prefix| [prefix.staff_only? ? t("prefixes.staff_option", name: prefix.name) : prefix.name, prefix.id] }
    options_for_select([[t("prefixes.no_prefix"), ""], *choices], selected)
  end
end
