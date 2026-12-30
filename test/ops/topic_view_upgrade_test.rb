require "test_helper"
require_relative "../../db/migrate/20261222044000_keep_topic_view_counts"

class TopicViewUpgradeTest < ActiveSupport::TestCase
  test "a rollback protects counted views and leaves both kinds of topic follow intact" do
    reader = create_member
    forum = Category.create!(name: "Club").forums.create!(name: "Trips")
    topic = forum.start_topic(reader, "Lake", "Swans")
    follows = %w[bookmark subscription].map do |kind|
      TopicFollow.create!(member: reader, topic: topic, kind: kind).attributes
    end

    migration = KeepTopicViewCounts.new
    ApplicationRecord.with_connection do |db|
      migration.suppress_messages do
        topic.record_view
        assert_raises(ActiveRecord::IrreversibleMigration) { migration.exec_migration(db, :down) }
        assert_equal 1, topic.reload.view_count
        topic.update_column(:view_count, 0)
        migration.exec_migration(db, :down)
        assert_not db.column_exists?(:topics, :view_count)
        assert_equal follows, TopicFollow.where(topic: topic).order(:id).map(&:attributes)
        migration.exec_migration(db, :up)
        assert_equal 0, topic.reload.view_count
      end
    end
  end
end
