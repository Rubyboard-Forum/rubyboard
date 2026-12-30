module SmileyFixture
  def self.rows
    photo = { "id_smiley" => 1, "code" => ":camera:", "description" => "À la plage",
      "smiley_row" => 0, "smiley_order" => 1, "hidden" => 0 }
    [
      row("smf20", "a3", "definition", 1, photo.merge("filename" => "camera.gif")),
      row("smf21", "a4", "definition", 1, photo),
      row("smf21", "a4", "definition", 2, photo.merge("id_smiley" => 5, "code" => ":missing:", "hidden" => 2)),
      row("smf21", "a4", "mapping", 1, "id_smiley" => -1, "smiley_set" => "old", "filename" => "../loose.png"),
      row("smf21", "a4", "mapping", 2, "id_smiley" => 1, "smiley_set" => "club", "filename" => "camera.png"),
      row("smf21", "a4", "setting", 1, "variable" => "smiley_sets_names", "value" => "Club\r\nFilms")
    ]
  end

  def self.check!(actual)
    order = ->(entry) { entry.values_at("catalog", "kind", "id") }
    raise "Original smiley records changed" unless actual.sort_by(&order) == rows.sort_by(&order)
    actual.size
  end

  def self.row(engine, catalog, kind, id, fields)
    { "type" => "smiley_record", "engine" => engine, "catalog" => catalog * 16, "kind" => kind, "id" => id, "fields" => fields }
  end
  private_class_method :row
end
