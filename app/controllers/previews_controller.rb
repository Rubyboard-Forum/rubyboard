class PreviewsController < ApplicationController
  before_action :require_member

  def create
    body, markup = params.values_at(:body, :markup)
    return head :unprocessable_content unless body.is_a?(String) && body.length <= 10_000 && PostMarkup::FORMATS.key?(markup)

    if params[:post_id].present?
      id = Integer(params[:post_id].to_s, exception: false)
      return head :unprocessable_content unless id&.positive?
      post = Post.visible_to(current_member).find(id)
      return head :forbidden unless post.editable_by?(current_member) || post.staff_editable_by?(current_member)
      # Both visual and live-preview requests resolve this stored post.
      # Only the live preview sends a body post_id; the visual document
      # needs editable photo markers instead of expanded images.
      if request.request_parameters[:post_id].present?
        photos = PostImage.for_page([post]).fetch(post.id, [])
        inline_photo = helpers.inline_photo_renderer(post, photos, [])
      end
    end
    options = post&.rendering_options || {}
    smileys = options[:smileys_enabled] == false ? {} : helpers.smiley_shortcuts
    render json: { html: PostMarkup.render(body.gsub(/\r\n?/, "\n"), markup, smileys: smileys, inline_photo: inline_photo, **options) }
  end
end
