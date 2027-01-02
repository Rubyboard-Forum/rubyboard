module AddonEvents
  module PostEvents
    extend ActiveSupport::Concern

    included do
      after_create_commit { Rubyboard::Addons.publish(:post_created, self) }
      after_update_commit :notify_post_change
      after_destroy_commit { Rubyboard::Addons.publish(:post_deleted, self) }
      before_update :clear_post_links, if: -> { will_save_change_to_topic_id? || (will_save_change_to_removed_at? && removed?) }
    end

    private

    def notify_post_change
      if saved_change_to_removed_at?
        Rubyboard::Addons.publish(removed? ? :post_hidden : :post_restored, self)
      else
        Rubyboard::Addons.publish(:post_changed, self)
      end
    end

    def clear_post_links
      AddonLink.where(post_id: id).delete_all if AddonLink.table_exists?
    end
  end

  module TopicEvents
    extend ActiveSupport::Concern

    included do
      after_create_commit { Rubyboard::Addons.publish(:topic_created, self) }
      after_update_commit :notify_topic_change
      after_destroy_commit { Rubyboard::Addons.publish(:topic_deleted, self) }
      before_update :clear_topic_links, if: :will_save_change_to_forum_id?
    end

    private

    def notify_topic_change
      if saved_change_to_forum_id?
        Rubyboard::Addons.publish(:topic_moved, self)
      elsif (saved_changes.keys - ["updated_at", "view_count"]).any?
        Rubyboard::Addons.publish(:topic_changed, self)
      end
    end

    def clear_topic_links
      AddonLink.where(topic_id: id).delete_all if AddonLink.table_exists?
    end
  end

  Move = Data.define(:source_id, :destination_id, :first_id, :selected_ids)
end
