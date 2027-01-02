module ThemeTemplatesHelper
  def theme_slots(part)
    @theme_slots ||= {}
    @theme_slots[part] ||= begin
      source = @template_drafts&.fetch(part, nil) || board_skin&.template_sources&.fetch(part, nil)
      ThemeTemplate.new(part, source || ThemeTemplate::DEFAULTS.fetch(part)).slots
    end
  end

  def theme_author_slots
    @theme_author_slots ||= theme_slots("author").map(&:name)
  end

  # Adjacent signature and actions share the familiar row. Moving either
  # elsewhere creates a separate row, without ever losing the report link.
  def theme_message_slots
    @theme_message_slots ||= begin
      names = theme_slots("message").map(&:name)
      position = names.index("signature")
      if position && names[position + 1] == "actions"
        names[position, 2] = ["footer"]
      end
      names
    end
  end

  def theme_sidebar?
    board_design["sidebar"] != "inline" && board_design["index"] != "activity"
  end
end
