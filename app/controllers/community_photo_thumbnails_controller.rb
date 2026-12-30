class CommunityPhotoThumbnailsController < ApplicationController
  WIDTH = 256
  HEIGHT = 192

  def show
    return head :not_found if current_member && !current_member.show_images?

    plugin = BoardExtension.enabled.plugins.find_by(id: params[:plugin_id])
    return head :not_found unless plugin&.visible_to?(current_member) && plugin.component == "photo_strip"

    scope = CommunityPlugins.new(plugin, current_member).photos_scope.where(id: params[:id], post_id: params[:post_id])
    image = scope.select(:id, :created_at).first
    return head :not_found unless image

    key = ["community-photo-thumbnail-v1", image.id, image.created_at.utc.iso8601(6)]
    response.headers["Vary"] = "Cookie"
    response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
    response.headers["X-Content-Type-Options"] = "nosniff"
    expires_in 0.seconds, public: false, must_revalidate: true
    return unless stale?(etag: key, public: false)

    preview = Rails.cache.fetch(key, expires_in: 1.day) do
      jpeg = scope.where(created_at: image.created_at).pick(:jpeg)
      raise ActiveRecord::RecordNotFound unless jpeg

      BoardImage.new(jpeg).theme_artwork(WIDTH, HEIGHT)
    end
    send_data preview, type: "image/jpeg", disposition: "inline", filename: "thumbnail.jpg"
  rescue BoardImage::Invalid, ActiveRecord::RecordNotFound, SystemCallError, IOError
    head :not_found
  end
end
