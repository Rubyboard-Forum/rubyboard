class DraftPhotosController < ApplicationController
  before_action :require_member

  def show
    field = params[:preview] == "1" ? :encoded_thumbnail : :encoded_data
    data = DraftPhoto.visible_to(current_member, moderation: true).where(id: params[:id]).pick(field)
    return head :not_found if data.blank?

    response.headers["Cache-Control"] = "private, no-store"
    response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
    response.headers["X-Content-Type-Options"] = "nosniff"
    send_data Base64.strict_decode64(data), type: "image/jpeg", disposition: "inline", filename: "photo.jpg"
  end
end
