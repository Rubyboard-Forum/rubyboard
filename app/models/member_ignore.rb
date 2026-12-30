class MemberIgnore < ApplicationRecord
  belongs_to :member
  belongs_to :ignored, class_name: "Member"

  # Ignore is a reading preference. Keep staff contributions available in
  # their assigned forums, pinned announcements, and moderator case work.
  def self.collapsed_authors(member, topic, authors)
    return Set.new unless member && !topic.pinned? && !ForumAccess.for(member).moderator?(topic.forum_id)

    ignored_ids = where(member: member, ignored_id: authors.map(&:id)).pluck(:ignored_id).to_set
    authors.select do |author|
      ignored_ids.include?(author.id) && collapsible?(member, topic, author)
    end.map(&:id).to_set
  end

  # Search results follow the same reading preference as the topic page.
  # Fetch the reader's ignored IDs once for the whole result page.
  def self.collapsed_post_ids(member, posts)
    return Set.new unless member && posts.any?

    ignored_ids = where(member: member, ignored_id: posts.map(&:member_id).uniq).pluck(:ignored_id).to_set
    posts.select do |post|
      ignored_ids.include?(post.member_id) && collapsible?(member, post.topic, post.member)
    end.map(&:id).to_set
  end

  def self.collapsible?(member, topic, author)
    !topic.pinned? && !ForumAccess.for(member).moderator?(topic.forum_id) &&
      !author.staff? && !ForumAccess.for(author).moderator?(topic.forum_id)
  end
end
