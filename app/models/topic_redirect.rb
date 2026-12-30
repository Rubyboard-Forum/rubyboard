# Old topic numbers survive merges. Always resolve the destination through
# the current reader's permissions before issuing a redirect.
class TopicRedirect < ApplicationRecord
  self.primary_key = :old_id
  belongs_to :topic
end
