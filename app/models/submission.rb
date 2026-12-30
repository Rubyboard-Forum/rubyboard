# The receipt outlives the post so a browser retry cannot recreate a removal.
class Submission < ApplicationRecord
  belongs_to :member
  belongs_to :destination, polymorphic: true
end
