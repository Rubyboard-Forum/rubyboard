module ImportedInboxRecordsHelper
  def earlier_inbox_title(entry)
    if entry.request?
      t("earlier_inbox.sent", name: entry.peer.name)
    elsif entry.engine.start_with?("smf")
      inbox_text(entry.fields.fetch("rule_name")).presence || t("earlier_inbox.rule", number: entry.origin_id)
    else
      inbox_code(:checks, entry.fields["rule_check"]) + " · " + phpbb_action(entry.fields)
    end
  end

  def phpbb_action(fields)
    action = fields.fetch("rule_action")
    return inbox_code(:actions, action) unless action == 1
    id = fields.fetch("rule_folder_id")
    id.zero? ? t("earlier_inbox.to_inbox") : t("earlier_inbox.to_folder", number: id)
  end

  def phpbb_condition(fields)
    code = fields.fetch("rule_connection")
    value = case code
    when 1..6 then inbox_text(fields.fetch("rule_string"))
    when 9 then fields.fetch("rule_user_id")
    when 10 then fields.fetch("rule_group_id")
    end
    inbox_code(:connections, code, value: value)
  end

  def inbox_code(group, code, **options)
    fallback = code.nil? ? t("earlier_inbox.unknown") : t("earlier_inbox.code", number: code)
    t("earlier_inbox.#{group}.n#{code}", default: fallback, **options)
  end

  # Show control characters visibly, including embedded NUL. Keep the
  # original strings in the member download and in the move package.
  def inbox_text(text)
    text.gsub(/[\u0000-\u001f\u007f-\u009f\u202a-\u202e\u2066-\u2069]/) { |c| format("\\u%04x", c.ord) }
  end
end
