# Seed only a fresh disposable Rails test board for the owner and moderator UI rehearsal.
raise "Use an empty disposable test database" unless Rails.env.test? && ENV["DISPOSABLE_TEST"] == "yes" && Member.none? && Forum.none?
password = ENV.fetch("BOARD_PASS")
owner = Member.create!(name: "Host", email: "host@example.invalid", password: password, verified_at: Time.current,
  locale: ENV.fetch("FLOW_LOCALE", "en"), role: "owner")
moderator = Member.create!(name: "Reviewer", email: "reviewer@example.invalid", password: password, verified_at: Time.current,
  locale: ENV.fetch("FLOW_LOCALE", "en"))
source = "river"
author = Member.create!(name: "ArchiveWriter", suspended_at: Time.current)
reporter = Member.create!(name: "ArchiveReader", suspended_at: Time.current)
[[author, 10], [reporter, 11]].each do |member, original|
  ArchiveIdentity.create!(member: member, status: "active", earlier_name: member.name)
  ImportReference.create!(source: source, kind: "author", original_id: original, local_id: member.id, original_name: member.name)
end
forum = Category.create!(name: "Club").forums.create!(name: "Historical discussions", access_mode: "groups")
group = Group.create!(name: "Review team")
group.members << moderator
forum.forum_grants.create!(audience: "group", group: group, can_view: true, can_read: true, can_moderate: true)
topic = forum.start_topic(author, "An archived report", "Current synthetic writing to be reviewed.")
post = topic.posts.sole
[[forum, "forum", 7], [topic, "topic", 8], [post, "post", 9]].each do |target, kind, original|
  ImportReference.create!(source: source, kind: kind, original_id: original, local_id: target.id)
end
origin = SecureRandom.hex(16)
records = [0, 1].each_with_index.map do |closed, index|
  id = index + 1
  row = BoardMove::HistoryRecord.build({ "kind" => "report", "table" => "reports", "id" => id, "time" => 1_608_000_000,
    "actor" => 11, "member" => 10, "forum" => 7, "topic" => 8, "post" => 9,
    "data" => { "report_id" => id, "report_closed" => closed, "pm_id" => 0, "user_id" => 11,
      "current_poster_id" => 10, "current_forum_id" => 7, "current_topic_id" => 8, "post_id" => 9,
      "report_text" => "Original private synthetic statement." } }, engine: "phpbb33", origin: origin)
  BoardMove::HistoryImport.new(source).add(row, issues: [])
end
paths = Rails.application.routes.url_helpers
puts({ source: source, owner: owner.name, moderator: moderator.name, review: paths.admin_historical_reports_path(source),
  eligible: records.first.id, closed: records.last.id, queue: paths.moderation_reports_path, post: paths.post_path(post) }.to_json)
