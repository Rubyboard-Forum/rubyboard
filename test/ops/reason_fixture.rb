module ReasonFixture
  def self.rows
    first_part = "x" * (128 * 1024 - 1)
    second_part = "é & <literal>"
    [
      row("phpbb30", "a", 0, "reason_title" => "warez", "reason_description" => "{L_REPORT_WAREZ}", "reason_order" => 0),
      row("phpbb31", "b", 4, "reason_title" => "Other", "reason_description" => "Keep <b>literal</b> [b] native text", "reason_order" => 4),
      row("phpbb32", "c", 65_535, "reason_title" => "", "reason_description" => "", "reason_order" => 65_535),
      row("phpbb33", "d", 7, "reason_title" => "Long explanation", "reason_description" => "", "reason_order" => 2,
        "description_parts" => 2, "description_bytes" => first_part.bytesize + second_part.bytesize),
      part("d", 7, 1, first_part), part("d", 7, 2, second_part),
      row("mybb18", "e", 1, "title" => "<lang:report_reason_other>", "appliesto" => "all", "extra" => 1, "disporder" => 99),
      row("mybb18", "e", 0, "title" => "Dormant café", "appliesto" => "", "extra" => -1, "disporder" => 0),
      row("rubyboard", "f", 1, "label" => "Print exchange", "position" => 5, "enabled" => 0, "require_details" => 1)
    ]
  end

  def self.check!(actual)
    order = ->(record) { record.values_at("catalog", "kind", "id") }
    sorted = actual.sort_by(&order)
    raise "Reporting reason archive changed across transfer" unless sorted == rows.sort_by(&order)
    sorted
  end

  def self.row(engine, catalog, id, fields)
    { "type" => "reason_record", "catalog" => catalog * 32, "engine" => engine, "kind" => "reason", "id" => id, "fields" => fields }
  end

  def self.part(catalog, reason, part, text)
    { "type" => "reason_record", "catalog" => catalog * 32, "engine" => "phpbb33", "kind" => "description", "id" => reason * 256 + part,
      "fields" => { "reason_id" => reason, "part" => part, "text" => text } }
  end
  private_class_method :row, :part
end
