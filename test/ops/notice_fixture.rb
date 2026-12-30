module NoticeFixture
  def self.rows
    inline = row("phpbb31", "e1", 1, "notice", "uid" => "x11116dz", "bitfield" => "QA==",
      "flags" => "7", "text" => "[b:x11116dz]Ask a volunteer ☕[/b:x11116dz]", "enabled" => 1)
    unknown = row("phpbb32", "e2", 1, "notice", "uid" => "", "bitfield" => "",
      "flags" => "0", "text" => "<t>Opening hours</t>", "enabled" => nil)
    start = "<r>Contact club staff\n".ljust(131_071, ".")
    last = "🦊 &amp; pine</r>"
    parts = [start, last].map.with_index(1) { |text, n| row("phpbb33", "e3", n, "part", "text" => text) }
    head = row("phpbb33", "e3", 1, "notice", "uid" => "", "bitfield" => "", "flags" => "7", "text" => "",
      "parts" => 2, "bytes" => start.bytesize + last.bytesize, "enabled" => 0)
    [inline, unknown, *parts.reverse, head]
  end

  def self.check!(actual)
    order = ->(entry) { entry.values_at("catalog", "kind", "id") }
    raise "Private contact notice changed" unless actual.sort_by(&order) == rows.sort_by(&order)
    actual.size
  end

  def self.row(engine, catalog, id, kind, fields)
    { "type" => "notice_record", "engine" => engine, "catalog" => catalog * 16, "kind" => kind, "id" => id, "fields" => fields }
  end
  private_class_method :row
end
