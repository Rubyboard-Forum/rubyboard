module DraftPhotosHelper
  def draft_image_src(photo)
    photo.thumbnail_size.positive? ? draft_photo_path(photo, preview: 1) : draft_photo_path(photo)
  end

  def draft_photo_link(photo)
    url = draft_photo_path(photo)
    description = photo.alt_text.presence || t("draft_photos.no_description")
    content = if current_member.show_images?
      image_tag(draft_image_src(photo), alt: description, loading: "lazy", decoding: "async")
    else
      t("reading.photo_link", description: description)
    end
    link_to(content, url)
  end

  def draft_photo_renderer(photos, placed)
    available = photos.index_by(&:id)
    lambda do |id, _|
      next unless (photo = available[id]) && !placed.include?(id)
      placed << id
      tag.span(draft_photo_link(photo), class: "inline-photo")
    end
  end

  def unplaced_photos(photos, placed)
    remaining = photos.reject { |photo| placed.include?(photo.id) }
    return if remaining.empty?
    tag.div class: "post-photos" do
      safe_join(remaining.map do |photo|
        tag.figure(safe_join([draft_photo_link(photo), tag.figcaption(photo.alt_text)]), class: "preview-photo")
      end)
    end
  end
end
