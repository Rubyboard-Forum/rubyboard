# DISPOSABLE_TEST=yes bin/rails runner test/ops/spam_rules_fixture.rb
# Sign in as an existing test owner and follow the link from Spam protection.
abort "Use a dedicated SQLite test database" unless Rails.env.test? && ENV["DISPOSABLE_TEST"] == "yes" &&
  ENV.fetch("DATABASE_URL", "").start_with?("sqlite3:/")
ApplicationRecord.transaction do
  [
    ["phpbb33", "words", "word_rule", { "word_id" => 1, "word" => "buy now", "replacement" => "<em>never used</em>" }],
    ["phpbb31", "disallow", "name_rule", { "disallow_id" => 2, "disallow_username" => "NewHost" }],
    ["mybb18", "badwords", "word_rule", { "bid" => 3, "badword" => "C++", "replacement" => "", "regex" => 0 }],
    ["mybb18", "badwords", "word_rule", { "bid" => 4, "badword" => "ab.*", "replacement" => "", "regex" => 1 }]
  ].each do |engine, table, kind, data|
    row = BoardMove::HistoryRecord.build({ "kind" => kind, "table" => table, "time" => 0,
      "id" => data.values.first, "data" => data }, engine: engine, origin: SecureRandom.hex(16))
    BoardMove::HistoryImport.new("earlier").add(row, issues: [])
  end
end
puts "Four unadopted entries at /admin/spam/rules"
