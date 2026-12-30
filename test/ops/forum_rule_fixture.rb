# Three independent rows. The working copy, original and released text
# intentionally differ so a partially successful import cannot pass.
module ForumRuleFixture
  def self.rows(engine)
    original = { "rules" => "<em>Staff wording</em>\n[quote]Cámara[/quote]", "rulestitle" => "Private title", "rulestype" => 0 }
    native = { "forum_rules" => "<t>Suppressed wording &amp; text</t>", "forum_rules_uid" => "1234abcd",
      "forum_rules_bitfield" => "AQ==", "forum_rules_options" => 7, "forum_rules_link" => "https://example.test/hidden" }
    released = { "title" => "", "body" => "Credit the photographer.", "link" => "",
      "mode" => engine == "mybb18" ? "compose" : "inline" }
    [
      { "forum" => 1, "origin_id" => 42, "scope" => "discussion", "engine" => "mybb18", "label" => "Pictures",
        "original" => original, "presentation" => released, "prepared" => released.merge("body" => "Unpublished correction") },
      { "forum" => 2, "origin_id" => 42, "scope" => "discussion", "engine" => "phpbb33", "label" => "Private",
        "original" => native, "presentation" => nil },
      { "forum" => 0, "origin_id" => 43, "scope" => "category", "engine" => "mybb18", "label" => "Former category",
        "original" => original.merge("rules" => "Detached wording", "rulestype" => 3), "presentation" => nil }
    ]
  end

  def self.check!(engine, records, forums)
    expected = rows(engine)
    raise "Missing or unexpected forum rules" unless records.size == expected.size
    expected.each do |rule|
      actual = records.find { |item| item["label"] == rule["label"] }
      unless actual&.except("forum", "type") == rule.except("forum") &&
          (rule["forum"].zero? ? actual["forum"].zero? : forums.fetch(actual.fetch("forum")) == rule["label"])
        raise "Changed private rules, presentation, draft or forum reference"
      end
    end
  end
end
