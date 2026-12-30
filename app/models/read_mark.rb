class ReadMark < ApplicationRecord
  belongs_to :member
  belongs_to :topic

  # Mark the visible posts that exist at the moment of the click. A board
  # announcement belongs to its home forum even when pinned elsewhere.
  def self.catch_up(member, forum: nil)
    transaction do
      posts = Post.visible_to(member)
      posts = posts.where(topic_id: forum.topics.select(:id)) if forum
      advance(member, posts.group(:topic_id).maximum(:id))
    end
  end

  # Compare with the stored position inside the write. A slower tab must
  # never move a reader backwards or replace progress from another device.
  def self.advance(member, positions)
    rows = positions.map do |topic_id, post_id|
      { member_id: member.id, topic_id: topic_id, post_id: post_id }
    end
    Member.transaction do
      next unless Member.lock.find_by(id: member.id)&.login_allowed?

      rows.each_slice(250) do |batch|
        upsert_all(batch, unique_by: [:member_id, :topic_id],
          on_duplicate: Arel.sql(<<~SQL.squish))
            post_id = CASE WHEN read_marks.post_id > excluded.post_id THEN read_marks.post_id ELSE excluded.post_id END
          SQL
      end
    end
  end
end
