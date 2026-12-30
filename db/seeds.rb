# Start with open forums and no identities or messages.
return if Category.exists?

ApplicationRecord.transaction do
  community = Category.create!(name: "Community")
  workbench = Category.create!(name: "Workbench")
  community.forums.create!(name: "Announcements", description: "News and notices from the people who run the board.")
  community.forums.create!(name: "Introductions", description: "Say hello and tell us how you found your way here.")
  community.forums.create!(name: "General Discussion", description: "Questions, stories and conversations about our shared interests.")
  workbench.forums.create!(name: "Showcase", description: "Share a project, a work in progress or something you made.")
  workbench.forums.create!(name: "Help & Support", description: "Ask for advice or lend a hand.")
  workbench.forums.create!(name: "Off Topic", description: "Music, films and everything else.")
end
