class ForumArtworkLink < ApplicationRecord
  belongs_to :forum_artwork
  belongs_to :post, optional: true
  belongs_to :topic, optional: true
end
