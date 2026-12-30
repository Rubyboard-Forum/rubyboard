require "base64"

# Public requests only select a rendered PNG. Keep the optional metadata
# in source images encrypted and include the actual bytes in disk quotas.
module ArtworkStorage
  extend ActiveSupport::Concern

  included do
    encrypts :encoded_original
    attr_readonly :byte_size, :encoded_original
    before_create :check_artwork_budget
  end

  def original=(bytes)
    unless bytes.is_a?(String) && bytes.bytesize.between?(1, BoardMove::ArtworkRecord::MAX_BYTES)
      raise BoardMove::Invalid, "Invalid original artwork size"
    end
    self.byte_size = bytes.bytesize
    self.encoded_original = Base64.strict_encode64(bytes)
  end

  def original
    bytes = Base64.strict_decode64(encoded_original)
    raise BoardMove::Invalid, "Original artwork size changed" unless bytes.bytesize == byte_size
    bytes
  rescue ArgumentError, TypeError, ActiveRecord::Encryption::Errors::Base
    raise BoardMove::Invalid, "Could not read the original artwork"
  end

  private

  def check_artwork_budget
    MediaBudget.check!(byte_size + (has_attribute?(:preview) ? preview.bytesize : 0))
  end
end
