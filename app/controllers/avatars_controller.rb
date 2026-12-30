class AvatarsController < ApplicationController
  skip_around_action :reading_preferences, only: :show
  before_action :require_member, except: :show
  rate_limit to: 10, within: 10.minutes, only: :update, by: -> { current_member.id }

  def show
    data = Avatar.public_jpeg!(params[:member_id], params[:version])
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
    send_data data, type: "image/jpeg", disposition: "inline", filename: "avatar.jpg"
  end

  def edit
  end

  def update
    Avatar.replace!(current_member, params[:avatar_upload])
    redirect_to edit_avatar_path, notice: "Avatar updated.", status: :see_other
  rescue BoardImage::Invalid => error
    flash.now[:alert] = error.message
    render :edit, status: :unprocessable_content
  end

  def destroy
    Avatar.remove!(current_member)
    redirect_to edit_avatar_path, notice: "Your classic avatar is back.", status: :see_other
  end
end
