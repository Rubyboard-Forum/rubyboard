class ForumArtworkVariant < ApplicationRecord
  include ArtworkStorage
  belongs_to :forum_artwork
end
