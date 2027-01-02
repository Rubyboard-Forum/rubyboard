# A starter layout is only for a new board.
return if Category.exists? || Member.exists?

ApplicationRecord.transaction do
  community = Category.create!(name: "Community")
  workbench = Category.create!(name: "Workbench")
  StarterAnnouncement.create!(community)
  community.forums.create!(name: "Introductions", description: "Say hello and tell us how you found your way here.")
  community.forums.create!(name: "General Discussion", description: "Questions, stories and conversations about our shared interests.")
  workbench.forums.create!(name: "Showcase", description: "Share a project, a work in progress or something you made.")
  workbench.forums.create!(name: "Help & Support", description: "Ask for advice or lend a hand.")
  workbench.forums.create!(name: "Off Topic", description: "Music, films and everything else.")
end
