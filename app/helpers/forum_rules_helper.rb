module ForumRulesHelper
  def current_forum_rule(forum)
    return unless forum_access.allowed?(forum, :read)

    @forum_rules_by_forum ||= {}
    @forum_rules_by_forum.fetch(forum.id) do
      @forum_rules_by_forum[forum.id] = ForumRule.find_by(forum_id: forum.id)
    end
  end

  def forum_rule_title(presentation)
    presentation.fetch("title").presence || t("forum_rules.title")
  end

  def forum_rule_mode_options
    BoardMove::ForumRuleRecord::MODES.map { |mode| [t("forum_rules.modes.#{mode}"), mode] }
  end
end
