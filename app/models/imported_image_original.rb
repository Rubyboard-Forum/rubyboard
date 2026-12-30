require "base64"

# Private migration provenance only. Every browser and personal download uses
# the processed image. Neither filenames nor the original metadata are needed.
class ImportedImageOriginal < ApplicationRecord
  class Invalid < BoardMove::Invalid; end

  belongs_to :member
  belongs_to :post_image, optional: true
  belongs_to :avatar, optional: true
  encrypts :sha256, :binding_digest, :encoded_data
  attr_readonly :post_image_id, :avatar_id, :member_id, :byte_size, :sha256, :binding_digest, :encoded_data

  def self.store!(image, bytes)
    unless bytes.is_a?(String) && bytes.bytesize.between?(1, BoardImage::MAX_BYTES)
      raise Invalid, "Invalid original image size"
    end

    transaction do
      image.reload
      binding = binding_for(image)
      raise Invalid, "Original image owner or destination is unavailable" unless binding

      MediaBudget.check!(bytes.bytesize)
      create!(**reference(image), member_id: image.member_id, byte_size: bytes.bytesize,
        sha256: Digest::SHA256.hexdigest(bytes), binding_digest: binding, encoded_data: Base64.strict_encode64(bytes))
    end
  end

  def self.for_image(image)
    where(reference(image)).select(:id).first
  end

  # A changed attachment relationship or user avatar must never restore stale
  # metadata, even if the new visible photo has the same dimensions.
  def bytes_for(image, removed_post: nil)
    reload
    image.reload
    return unless member_id == image.member_id && self.class.reference(image).all? { |key, value| self[key] == value }
    current = self.class.binding_for(image, removed_post: removed_post)
    return unless current && binding_digest == current

    bytes = Base64.strict_decode64(encoded_data)
    unless bytes.bytesize == byte_size && bytes.bytesize.between?(1, BoardImage::MAX_BYTES) &&
        Digest::SHA256.hexdigest(bytes) == sha256
      raise Invalid, "Stored original image failed verification"
    end
    bytes
  rescue ActiveRecord::RecordNotFound
    nil
  rescue ArgumentError, TypeError, ActiveRecord::Encryption::Errors::Base
    raise Invalid, "Stored original image failed verification"
  end

  def self.reference(image)
    case image
    when PostImage then { post_image_id: image.id }
    when Avatar then { avatar_id: image.id }
    else raise Invalid, "Unknown image parent"
    end
  end

  def self.binding_for(image, removed_post: nil)
    owner = Member.where(id: image.member_id, closed_at: nil)
    fields = case image
    when PostImage
      posts = removed_post ? Post.removed.where(id: removed_post.id) : Post.all
      return unless owner.exists? && posts.where(id: image.post_id, member_id: image.member_id).exists?

      ["image", image.id, image.member_id, image.post_id, Digest::SHA256.hexdigest(image.jpeg)]
    when Avatar
      version = owner.pick(:avatar_version)
      return if version.blank?

      ["avatar", image.id, image.member_id, version, Digest::SHA256.hexdigest(image.jpeg_data)]
    else
      raise Invalid, "Unknown image parent"
    end
    Digest::SHA256.hexdigest(JSON.generate(fields))
  end
end
