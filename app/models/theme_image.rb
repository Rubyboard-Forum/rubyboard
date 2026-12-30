require "digest"

# Only the normalized image leaves the board. The original, its path and
# camera metadata are never stored. A new picture gets a new URL.
class ThemeImage < ApplicationRecord
  SIZES = {
    "banner" => [1920, 900], "logo" => [480, 240], "background" => [768, 768],
    "read" => [96, 96], "unread" => [96, 96], "category" => [96, 96],
    "topic" => [96, 96], "newtopic" => [96, 96], "locked" => [96, 96],
    "pinned" => [96, 96], "poll" => [96, 96]
  }.freeze
  SLOTS = SIZES.keys.freeze

  belongs_to :board_extension
  validates :slot, inclusion: { in: SLOTS }
  validates :digest, :data, presence: true
  before_create { MediaBudget.check!(data.bytesize) }

  def jpeg? = data.start_with?(BoardImage::JPEG_HEADER)
  def content_type = jpeg? ? "image/jpeg" : "image/png"
  def filename = "#{slot}.#{jpeg? ? 'jpg' : 'png'}"

  def self.convert(slot, bytes)
    width, height = SIZES.fetch(slot)
    unless bytes.is_a?(String) && bytes.bytesize.between?(1, BoardImage::MAX_BYTES)
      raise BoardExtension::Invalid, "Choose a PNG or JPEG up to 5 MB for the #{slot}."
    end

    BoardImage.new(bytes.b).theme_artwork(width, height)
  rescue BoardImage::Invalid, IOError, SystemCallError
    raise BoardExtension::Invalid, "Could not read the #{slot} image. Use a valid PNG or JPEG up to 20 megapixels."
  end

  def self.attach!(theme, images)
    images.each do |slot, bytes|
      theme.theme_images.create!(slot: slot, data: bytes, digest: Digest::SHA256.hexdigest(bytes))
    end
  end
end
