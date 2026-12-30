module Pinboard
  class Shelf
    def self.for(reader)
      Topic.visible_to(reader).where(pinned: true).order(board_pin: :desc).recent.preload(:forum)
    end
  end
end
