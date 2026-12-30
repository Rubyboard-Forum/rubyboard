# Six entries in one private MyBB catalog. The two tables have independent
# keys and the orphan must keep its reference even without a parent.
module HelpFixture
  def self.rows
    common = { "type" => "help_record", "engine" => "mybb18", "catalog" => "c2" * 16 }
    section = { "name" => "Darkroom", "description" => "Paper & film", "enabled" => 1,
      "usetranslation" => 0, "disporder" => 15 }
    article = section.merge("name" => "Prints", "sid" => 4, "document" => "<em>Label</em> prints.\nCámara 🎞")
    plain = section.merge("name" => "Equipment", "description" => "Borrowing a camera")
    [
      common.merge("kind" => "section", "id" => 27, "fields" => plain, "language_pack" => false),
      common.merge("kind" => "document", "id" => 38, "language_pack" => false,
        "fields" => plain.merge("sid" => 27, "name" => "Return dates", "document" => "Return the camera on Monday.")),
      common.merge("kind" => "section", "id" => 4, "fields" => section, "language_pack" => false),
      common.merge("kind" => "document", "id" => 4, "fields" => article, "language_pack" => false),
      common.merge("kind" => "document", "id" => 11, "language_pack" => false,
        "fields" => article.merge("sid" => 98, "enabled" => 0, "name" => "", "document" => "Private correction")),
      common.merge("kind" => "document", "id" => 17, "language_pack" => true,
        "fields" => article.merge("usetranslation" => 1, "name" => "h17_name", "document" => ""))
    ]
  end

  def self.check!(records)
    ordered = records.sort_by { |row| [row.fetch("kind"), row.fetch("id")] }
    expected = rows.sort_by { |row| [row.fetch("kind"), row.fetch("id")] }
    raise "Help catalog changed or lost its native section references" unless ordered == expected
    ordered
  end
end
