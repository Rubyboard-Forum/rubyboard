class MoveCheckpoint < ApplicationRecord
  belongs_to :category
  belongs_to :forum, optional: true
  belongs_to :topic, optional: true
end
