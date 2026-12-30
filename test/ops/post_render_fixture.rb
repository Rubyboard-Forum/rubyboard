module PostRenderFixture
  SETTINGS = [
    { "engine" => "phpbb33", "fields" => { "enable_bbcode" => 0, "enable_smilies" => 0, "enable_magic_url" => 0,
      "bbcode_uid" => "", "bbcode_bitfield" => "" } },
    { "engine" => "mybb18", "fields" => { "smilieoff" => 0 } },
    { "engine" => "phpbb31", "fields" => { "enable_bbcode" => 1, "enable_smilies" => 0, "enable_magic_url" => 1,
      "bbcode_uid" => "ur18p9mt", "bbcode_bitfield" => "QQ==" } },
    { "engine" => "smf21", "fields" => { "smileys_enabled" => 1 } }
  ].freeze

  def self.verify!(posts, rows)
    by_body = posts.to_h { |row| [row.fetch("body"), row.fetch("id")] }
    guest = by_body.keys.find { |body| body.start_with?("Guest post") }
    ordered = ["Hi", "Look at this", guest, BoardTransfer::NO_TEXT].map { |text| by_body.fetch(text) }
    actual = rows.to_h { |row| row.fetch_values("post", "source") }
    raise "Changed post renderer options" unless rows.size == ordered.size && actual == ordered.zip(SETTINGS).to_h
  end
end
