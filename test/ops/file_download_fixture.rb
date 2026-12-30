# Repeated names in three different scopes must not share a counter.
module FileDownloadFixture
  TOTALS = {
    "draft_file" => { "Original.txt" => 41, "Held.txt" => 42, "Reply.txt" => 43, "File.txt" => 44 },
    "mail_file" => { "Meeting.txt" => 51, "Absent.txt" => 52, "Held.txt" => 53, "Disguised.txt" => 54,
      "Policy.pdf" => 55, "Group.bin" => 56, "Café.txt" => 57 },
    "attachment" => { "Field notes.zip" => 16_777_215, "Old photo.gif.bin" => 12, "Damaged photo.jpg.bin" => 13,
      "Held.txt" => 14, "Unsafe.html" => 15, "Disguised.zip" => 16 },
    "image" => { "Native caption" => 21, "Guest photo" => 0 }
  }.freeze

  # Mix original file details with native-only labels. The photo and
  # ZIP share an upload time on one post to exercise phpBB 3.0 slots.
  DETAILS = {
    "Native caption" => { "uploaded" => 1_039_680_000, "filename" => "Private café.png", "comment" => "Old & unlisted" },
    "Field notes.zip" => { "uploaded" => 1_039_680_000, "filename" => "Earlier.zip", "comment" => "" },
    "Held.txt" => { "uploaded" => 0, "comment" => "Private held note" },
    "Unsafe.html" => { "filename" => "Before.html" },
    "Disguised.zip" => { "comment" => "Quarantined" }
  }.freeze

  def self.details!(rows)
    files = rows.fetch("image") + rows.fetch("attachment")
    actual = files.to_h { |row| [row["name"] || row.fetch("alt"), row.fetch("source_file")] }
    raise "Missing original file details" unless actual.size == 8 && actual.slice(*DETAILS.keys) == DETAILS
    actual
  end

  def self.write(writer, kind, bytes, **fields)
    if ENV["CHECK_FILE_DETAILS"] == "yes" && %w[attachment image].include?(kind)
      details = DETAILS[fields[:name] || fields.fetch(:alt)]
      fields[:source_file] = details if details
    end
    if ENV["CHECK_FILE_DOWNLOADS"] == "yes"
      name = fields[:name] || fields.fetch(:alt)
      counts = TOTALS.fetch(kind)
      fields[:downloads] = counts.fetch(name) { counts.fetch("#{name}.bin") }
    end
    writer.image(kind, bytes, **fields)
  end

  def self.check!(rows)
    totals = TOTALS.keys.to_h do |kind|
      files = rows.fetch(kind)
      counts = files.to_h { |row| [row["name"] || row.fetch("alt"), row.fetch("downloads")] }
      raise "Duplicate #{kind} in download fixture" unless counts.size == files.size
      [kind, counts]
    end
    raise "Missing or reassigned attachment download totals" unless totals == TOTALS
    totals
  end
end
