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
    elsif params[:submission_key].is_a?(String) && params[:photo_descriptions].present?
      draft = Draft.visible_to(current_member).working.find_by(submission_key: params[:submission_key])
      if draft && draft.version == params[:draft_version]
        private_photos = CompositionPhotos.new(current_member, params).for_editor(draft)
        removals = params[:remove_photos]
        private_photos.reject! { |photo| removals.include?(photo.id.to_s) } if removals.is_a?(Array)
        placed = []
        inline_photo = helpers.draft_photo_renderer(private_photos, placed)
      end
    end
    options = post&.rendering_options || {}
    smileys = options[:smileys_enabled] == false ? {} : helpers.smiley_shortcuts
    html = PostMarkup.render(body.gsub(/\r\n?/, "\n"), markup, smileys: smileys, inline_photo: inline_photo, **options)
    result = { html: html }
    result[:attachments] = helpers.unplaced_photos(private_photos, placed) if private_photos
    render json: result
  end
end
