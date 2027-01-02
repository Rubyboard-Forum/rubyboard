# One small upload per request keeps mobile retries cheap. The same
# submission key and draft version guard text, captions and removals.
class CompositionPhotos
  attr_reader :alt_text, :added

  def initialize(member, input)
    @member = member
    @upload = input[:image]
    @alt_text = input[:alt_text] if input[:alt_text].is_a?(String)
    @fields = input[:photo_descriptions]
    @remove = input.fetch(:remove_photos, [])
  end

  def uploading? = @upload.present? || alt_text.present?
  def requested? = uploading? || @fields.present? || @remove.present?
  def attached? = @image || @retained.present?

  def prepare!(draft:)
    return unless uploading?
    PostingPolicy.check_open!
    @image = PostImage.prepare!(@member, @upload, alt_text, draft: draft)
    @thumbnail = DraftPhoto.thumbnail(@image.jpeg) if draft
  end

  def for_editor(saved)
    return [] unless saved && !saved.stale_photos?
    saved.draft_photos.metadata.order(:id).map do |photo|
      photo.alt_text = description(photo) if @fields
      photo
    end
  end

  # Call only after checking the version under the destination lock.
  def apply!(saved, forum_id, publishing:)
    saved&.expire_photos!(Time.current)
    rows = saved ? saved.draft_photos.metadata.order(:id).to_a : []
    ids = rows.map { |photo| photo.id.to_s }
    raise Composition::Conflict unless valid_fields?(ids, publishing: publishing)
    @retained = rows.reject { |photo| @remove.include?(photo.id.to_s) }
    raise PostImage::Invalid, I18n.t("draft_photos.full") if @retained.size + (@image ? 1 : 0) > PostImage::PER_POST

    if @image || (publishing && attached?)
      ForumWrite.check!(@member, forum_id, :edit)
      PostingPolicy.check_open!
    end
    saved.draft_photos.where(id: @remove).delete_all if @remove.any?
    @retained.each do |photo|
      photo.alt_text = description(photo) if @fields
      raise PostImage::Invalid, I18n.t("editor.js.photo_description") if publishing && photo.alt_text.blank?
      raise PostImage::Invalid, I18n.t("photos.invalid") unless photo.valid?
      photo.save! if photo.changed?
    end
    return unless publishing

    [*@retained, @image].compact.each do |photo|
      SpamProtection.check_edit!(@member, "", photo.alt_text, forum_post: true)
    end
  end

  def remove_placements(body, markup)
    return body if @remove.empty?
    DraftPhoto.rewrite(body, markup, @remove.map(&:to_i).index_with(nil))
  end

  def save_to!(owner)
    @added = DraftPhoto.hold!(owner, @member, @image, thumbnail: @thumbnail) if @image
  end

  def queue_for!(review, saved)
    saved&.draft_photos&.update_all(draft_id: nil, post_review_id: review.id)
    save_to!(review)
  end

  def publish_to!(post, saved)
    DraftPhoto.publish_from!(saved, post) if @retained.any?
    @image&.attach_to!(post)
  end

  def matches_review?(review)
    return false if @remove.present?
    rows = review.draft_photos.metadata.order(:id).to_a
    if @image
      # In a file-form submission the last upload had no private id yet.
      last = rows.pop
      return false unless last && last.alt_text == @image.alt_text && last.reload.jpeg == @image.jpeg
    end
    matches_captions?(rows, :id)
  end

  def matches_post?(post, body)
    photos = PostImage.where(post: post, member: @member)
    rows = photos.where.not(draft_photo_id: nil).order(:draft_photo_id)
      .select(:id, :draft_photo_id, :alt_text).to_a
    if @image
      # A direct upload approved by staff received a private id in the queue.
      matching = photos.where(alt_text: @image.alt_text, jpeg: @image.jpeg)
      return false unless matching.exists?
      if (last = rows.last) && matching.exists?(last.id)
        caption_in_form = @fields.respond_to?(:key?) && @fields.key?(last.draft_photo_id.to_s)
        rows.pop unless caption_in_form
      end
    end
    return false unless matches_captions?(rows, :draft_photo_id)
    mapping = rows.to_h { |photo| [photo.draft_photo_id, photo.id] }
    post.body == DraftPhoto.rewrite(body, post.markup, mapping)
  end

  private

  def valid_fields?(ids, publishing:)
    return false unless @remove.is_a?(Array) && @remove.size <= PostImage::PER_POST && (@remove - ids).empty?
    return !publishing || ids.empty? if @fields.nil?
    return false unless @fields.respond_to?(:keys) && @fields.keys.sort == ids.sort
    @fields.values.all? { |text| text.is_a?(String) }
  end

  def description(photo, id = photo.id)
    caption = @fields[id.to_s] if @fields.respond_to?(:keys)
    caption.is_a?(String) ? caption.strip : photo.alt_text
  end

  def matches_captions?(rows, key)
    valid_fields?(rows.map { |row| row[key].to_s }, publishing: true) &&
      rows.all? { |photo| photo.alt_text == description(photo, photo[key]) }
  end
end
