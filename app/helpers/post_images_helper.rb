module PostImagesHelper
  # Only metadata fetched for this readable post is eligible for placement.
  # The image request itself independently rechecks access to the post.
  def inline_photo_renderer(post, photos, placed, show_images: true, downloads: false)
    available = photos.select { |photo| photo.post_id == post.id }.index_by(&:id)
    ->(id, _offset) do
      photo = available[id]
      next unless photo && !placed.include?(id)
      placed << id
      url = post_image_path(post, photo)
      content = if show_images && (!current_member || current_member.show_images?)
        image_tag(url, alt: photo.alt_text, loading: "lazy", decoding: "async")
      else
        t("reading.photo_link", description: photo.alt_text)
      end
      link = link_to(content, url)
      link = safe_join([link, photo_download_control(post, photo)]) if downloads
      tag.span(link, class: "inline-photo")
    end
  end

  def photo_download_control(post, photo)
    path = post_image_path(post, photo, download: "1", theme_preview: @preview_extension&.id)
    link = link_to(t("file_downloads.photo"), path, download: true,
      aria: { label: t("file_downloads.photo_named", description: photo.alt_text) })
    tag.span(safe_join([link, file_download_count(photo)], " · "), class: "photo-download")
  end

  def file_download_count(file)
    t("file_downloads.count", count: file.download_count, formatted: number_with_delimiter(file.download_count))
  end
end
