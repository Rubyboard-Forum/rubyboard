# bin/rails runner test/ops/earlier_alerts_fixture.rb
# Only a disposable SQLite test DB. Set DISPOSABLE_TEST=yes and FIXTURE_PASSWORD.
abort "Use a dedicated SQLite test database" unless Rails.env.test? && ENV["DISPOSABLE_TEST"] == "yes" &&
  ENV.fetch("DATABASE_URL", "").start_with?("sqlite3:/")
password = ENV.fetch("FIXTURE_PASSWORD")
ApplicationRecord.transaction do
  { "EarlierReader" => "en", "EarlierLector" => "es-ES" }.each_with_index do |(name, locale), index|
    id = 81 + index
    member = Member.create!(name: name, email_less_status: "active", password: password, locale: locale)
    ArchiveIdentity.create!(member: member, status: "active", claimed_at: Time.current)
    ImportReference.create!(kind: "claimed_author", source: "earlier", original_id: id, local_id: member.id)
    origin = SecureRandom.hex(16)
    27.times do |n|
      stamp = 1_608_000_000 + n * 1800
      data = { "notification_id" => n + 1, "notification_type_id" => n % 6 + 1, "user_id" => id,
        "notification_type_name" => "notification.type.#{%w[quote topic bookmark post pm forum][n % 6]}",
        "notification_read" => n % 2, "notification_time" => stamp, "item_id" => n + 1, "item_parent_id" => 1 }
      record = BoardMove::HistoryRecord.build({ "kind" => "alert_history", "table" => "notifications",
        "id" => n + 1, "time" => stamp, "member" => id, "data" => data }, engine: "phpbb33", origin: origin)
      # A claimed import has changed the reference kind, so install the
      # matching historical links directly in this UI-only fixture.
      ImportedHistory.create!(source: "earlier", origin: origin, engine: record["engine"], kind: record["kind"],
        original_table: record["table"], original_id: record["id"], payload: JSON.generate(record),
        member_id: member.id, occurred_at: Time.at(stamp).utc)
    end
    raise "Missing earlier alerts" unless EarlierAlert.for_member(member).count == 27
  end
end
puts "EarlierReader (en) and EarlierLector (es-ES), /alerts/earlier"
