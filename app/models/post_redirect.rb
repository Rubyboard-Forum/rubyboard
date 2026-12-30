class PostRedirect < ApplicationRecord
  self.primary_key = :post_id
  belongs_to :topic
end
