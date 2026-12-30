# DISPOSABLE_TEST=yes bin/rails runner test/ops/spam_test_fixture.rb
# Sign in as an existing test owner and open /admin/spam/test.
abort "Use a dedicated SQLite test database" unless Rails.env.test? && ENV["DISPOSABLE_TEST"] == "yes" &&
  ENV.fetch("DATABASE_URL", "").start_with?("sqlite3:/")
owner = Member.find_by!(role: "owner")
ApplicationRecord.transaction do
  SpamSetting.current.update!(enabled: true, domains: "example.test", phrases: "buy now",
    new_member_links: 1, new_member_days: 7, new_member_posts: 3)
  BoardSetting.current.update!(review_first_post: true, links_per_post: 3)
  row = BoardMove::HistoryRecord.build({ "kind" => "word_rule", "table" => "badwords", "time" => 0, "id" => 42,
    "data" => { "bid" => 42, "badword" => "C++", "regex" => 0, "replacement" => "<em>never used</em>" } },
    engine: "mybb18", origin: SecureRandom.hex(16))
  BoardMove::HistoryImport.new("earlier").add(row, issues: [])
  entry = ImportedHistory.find_by!(origin: row.fetch("origin"))
  SpamRule.create!(imported_history: entry, kind: entry.kind, literal: "C++", enabled: true, editor: owner)
end
puts "Ready for /admin/spam/test. Use first, title Buy now and text C++ https://example.test, https://two.test"
