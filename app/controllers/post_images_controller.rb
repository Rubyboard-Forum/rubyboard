class PostImagesController < ApplicationController
  include FileDownloadCounting
  before_action :require_member, :load_editable_post, except: :show
  before_action :load_photo, only: %i[edit update destroy]
  rate_limit to: 20, within: 10.minutes, only: :create, scope: "post_images", name: "photo", by: -> { current_member.id }

  def show
    readable = Post.visible_to(current_member).where(id: params[:post_id]).select(:id)
    images = PostImage.where(post_id: readable)
    image_id, jpeg = images.where(id: params[:id]).pick(:id, :jpeg)
    return head :not_found unless jpeg

    response.headers["Cache-Control"] = "no-store"
    response.headers["Cross-Origin-Resource-Policy"] = "same-origin"
    response.headers["X-Content-Type-Options"] = "nosniff"
    download = params[:download] == "1"
    send_data jpeg, type: "image/jpeg", disposition: (download ? "attachment" : "inline"), filename: "photo.jpg"
    record_file_download(images, image_id) if download
  end

  def create
    @alt_text = params[:alt_text] if params[:alt_text].is_a?(String)
    PostImage.attach!(@post, current_member, params[:image], @alt_text)
    redirect_to helpers.post_link(@post), status: :see_other, notice: t("photos.added")
  rescue PostImage::Invalid, BoardImage::Invalid, SpamProtection::Blocked => error
    # Permissions can change while a large file is being decoded.
    ForumAccess.invalidate!
    PostImage.uncached { load_editable_post }
    @post_images = PostImage.for_page([@post])
    flash.now[:alert] = error.message
    render :retry, status: :unprocessable_content
  end

  def edit
    @description = @image.alt_text
  end

  def update
    @description = params[:alt_text] if params[:alt_text].is_a?(String)
    PostImage.describe!(@post, current_member, @image.id, @description, version: params[:version])
    redirect_to @return_path, status: :see_other, notice: t("photos.updated")
  rescue PostImage::StaleDescription
    reload_photo
    @conflict = true
    render :edit, status: :conflict
  rescue PostImage::Invalid, SpamProtection::Blocked => error
    reload_photo
    flash.now[:alert] = error.message
    render :edit, status: :unprocessable_content
  end

  def destroy
    PostImage.remove!(@post, current_member, @image.id, version: params[:version])
    destination = @return_options.any? ? personal_photos_path(@return_options.except(:from)) : @return_path
    redirect_to destination, status: :see_other, notice: t("photos.removed")
  rescue PostImage::StaleDescription
    redirect_to @return_path, status: :see_other, alert: t("photos.changed_remove")
  end

  private

  def reload_photo
    ForumAccess.invalidate!
    PostImage.uncached do
      load_editable_post
      load_photo
    end
  end

  def load_photo
    @image = PostImage.descriptions.where(post: @post, member: current_member).find(params[:id])
    @return_options = {}
    if params[:from] == "photos"
      @return_options = Pagination.return_pages(params, :page).merge(from: "photos")
      @return_options[:sort] = "largest" if params[:sort] == "largest"
      @return_path = personal_photos_path(@return_options.except(:from).merge(anchor: helpers.dom_id(@image)))
    else
      @return_path = helpers.post_link(@post)
    end
  end

  def load_editable_post
    @post = Post.visible_to(current_member).find(params[:post_id])
    raise ForumWrite::Forbidden unless @post.editable_by?(current_member)
    PostingPolicy.check_open!
  end
end
