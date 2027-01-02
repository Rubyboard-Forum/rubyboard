# Owner setup can close replies on this one starter grant. A normal edit
# goes through the full permission matrix in Administration.
class StarterAnnouncement
  FORUM = {
    name: "Announcements", description: "News and notices from the people who run the board.",
    access_mode: "public", parent_id: nil
  }.freeze
  GRANT = { audience: "members", can_view: true, can_read: true, can_reply: true, can_edit: true,
    can_create_topic: false, can_moderate: false }.freeze

  def self.create!(category)
    category.forums.create!(FORUM).forum_grants.create!(GRANT)
  end

  def self.initial_grant
    ForumGrant.joins(forum: :category).where(GRANT).where(forums: FORUM, categories: { name: "Community" })
  end
end
