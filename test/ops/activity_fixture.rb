module ActivityFixture
  def self.rows
    daily("smf20", "a", %w[0000-00-00 2001-01-02 2001-01-03 2001-01-04 2099-12-31]) +
      daily("smf21", "b", %w[0001-01-01 2002-01-02 2002-01-03 2002-01-04 2099-12-31]) +
      [0, 946_684_800, 946_771_200, 946_857_600, 4_294_967_295].map.with_index do |dateline, index|
        row("mybb18", "c", "totals", index + 1, "dateline" => dateline,
          "numusers" => index * 2, "numthreads" => index * 3, "numposts" => index.zero? ? 4_294_967_295 : index * 4)
      end
  end

  def self.check!(actual)
    order = ->(record) { record.values_at("catalog", "kind", "id") }
    sorted = actual.sort_by(&order)
    raise "Activity archive changed across transfer" unless sorted == rows.sort_by(&order)
    sorted
  end

  def self.daily(engine, catalog, dates)
    dates.map.with_index do |date, index|
      row(engine, catalog, "daily", index + 1, "date" => date, "hits" => index.zero? ? 16_777_215 : index * 100,
        "topics" => index, "posts" => index * 2, "registers" => index * 3, "most_on" => index.zero? ? 65_535 : index * 4)
    end
  end

  def self.row(engine, catalog, kind, id, fields)
    { "type" => "activity_record", "catalog" => catalog * 32, "engine" => engine, "kind" => kind, "id" => id, "fields" => fields }
  end
  private_class_method :daily, :row
end
