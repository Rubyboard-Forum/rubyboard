require "base64"

# A photograph stays private until its parent is published. A review takes
# ownership of the same encrypted bytes, so it never doubles the quota.
class DraftPhoto < ApplicationRecord
  RETENTION = 30.days
  THUMBNAIL_THRESHOLD = 96.kilobytes

  belongs_to :draft, optional: true
  belongs_to :post_review, optional: true
  encrypts :alt_text, :encoded_data, :encoded_thumbnail
  attr_readonly :byte_size, :encoded_data, :encoded_thumbnail, :thumbnail_size
  validates :alt_text, length: { maximum: PostImage::ALT_LIMIT },
    format: { without: /[[:cntrl:]\u2028\u2029]/ }, allow_nil: true

  scope :metadata, -> { select(:id, :draft_id, :post_review_id, :alt_text, :byte_size, :thumbnail_size, :created_at) }
  scope :for_member, ->(member) {
    where(draft_id: Draft.working.where(member: member).select(:id))
      .or(where(post_review_id: PostReview.where(member: member).select(:id)))
  }

  def self.visible_to(member, at: Time.current, moderation: false)
    return none unless member&.login_allowed?
    drafts = Draft.visible_to(member, at: at).working.where("updated_at > ?", at - RETENTION)
    reviews = PostReview.mine(member).pending
    reviews = reviews.or(PostReview.queue_for(member)) if moderation
    where(draft_id: drafts.select(:id)).or(where(post_review_id: reviews.select(:id)))
  end

  def self.thumbnail(jpeg)
    return if jpeg.bytesize <= THUMBNAIL_THRESHOLD
    BoardImage.new(jpeg).theme_artwork(480, 360)
  rescue BoardImage::Invalid, SystemCallError, IOError
    nil # The verified full image remains usable even without a preview.
  end

  def self.hold!(owner, member, image, thumbnail:)
    Member.lock.find(member.id)
    PostImage.check_quota!(member, image.jpeg.bytesize, thumbnail_size: thumbnail.to_s.bytesize)
    parent = owner.is_a?(Draft) ? { draft: owner } : { post_review: owner }
    create!(**parent, byte_size: image.jpeg.bytesize, alt_text: image.alt_text,
      encoded_data: Base64.strict_encode64(image.jpeg), thumbnail_size: thumbnail.to_s.bytesize,
      encoded_thumbnail: (Base64.strict_encode64(thumbnail) if thumbnail))
  end

  def jpeg = Base64.strict_decode64(encoded_data)
  def marker = "{{photo:#{id}}}"

  # Post image IDs are assigned on publication. Use the parser's byte
  # offsets so quoted examples, code and multibyte text survive unchanged.
  def self.rewrite(body, markup, replacements)
    return body if replacements.empty?
    text = body.b
    PostMarkup.photo_placements(body, markup).reverse_each do |offset, id|
      next unless replacements.key?(id)
      replacement = replacements[id]
      text[offset, "{{photo:#{id}}}".bytesize] = replacement ? "{{photo:#{replacement}}}" : ""
    end
    text.force_encoding(body.encoding)
  end

  def self.publish_from!(owner, post)
    replacements = {}
    owner.draft_photos.order(:id).each do |photo|
      image = PostImage.new(member: post.member, alt_text: photo.alt_text, jpeg: photo.jpeg, draft_photo_id: photo.id)
      photo.delete # Same transaction. Release the private allowance before checking the public one.
      image.attach_to!(post)
      replacements[photo.id] = image.id
    end
    text = rewrite(post.body, post.markup, replacements)
    post.update!(body: text) if text != post.body
  end

  def self.purge_expired!(now = Time.current)
    Draft.working.where(id: select(:draft_id)).where("updated_at <= ?", now - RETENTION).find_each do |draft|
      draft.with_lock { draft.expire_photos!(now) }
    rescue ActiveRecord::RecordNotFound
      # The author posted or discarded it between the scan and the lock.
    end
  end
end
