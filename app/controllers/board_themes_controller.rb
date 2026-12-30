class BoardThemesController < ApplicationController
  before_action :load_theme

  def show
    options = @theme.editable_options
    variables = (ThemePalette::COLORS + %w[lettering]).map { |key| "--skin-#{key}:#{options.fetch(key)};" }
    palette = @theme.palette
    variables << "--skin-font:#{palette.font};"
    variables << "--skin-note:#{palette.secondary_ink};"
    variables << "--skin-title-background:#{palette.title_background};"
    css = +"html[data-skin]{#{variables.join}}\n"
    slots = @theme.theme_images.pluck(:slot, :digest).to_h
    ThemeImage::SLOTS.each do |slot|
      digest = slots[slot]
      next unless digest&.match?(/\A[0-9a-f]{64}\z/)

      url = theme_image_path(@theme, slot, digest)
      css << image_rule(slot, url)
    end
    render plain: css, content_type: "text/css"
  end

  def image
    pictures = @theme.theme_images.where(slot: params[:slot], digest: params[:digest])
    response.set_header("X-Content-Type-Options", "nosniff")
    if @theme.live?
      # Check that this version is still served before accepting a
      # conditional request. Avoid reading the image blob on a cache hit.
      digest = pictures.pick(:digest) or raise ActiveRecord::RecordNotFound
      response.delete_header("Cache-Control")
      expires_in 0.seconds, public: false, must_revalidate: true
      return unless stale?(etag: digest, public: false, template: false)
    end
    picture = pictures.first!
    send_data picture.data, type: picture.content_type, disposition: "inline", filename: picture.filename
  end

  private

  def load_theme
    @theme = BoardExtension.themes.find(params[:id])
    allowed = @theme.active? || current_member&.staff? || (current_member && @theme.offered?)
    raise ActiveRecord::RecordNotFound unless allowed && @theme.valid_options?
  end

  # Only slot names and content digests reach these rules. Owners cannot
  # upload selectors, URLs, markup, fonts or executable stylesheets.
  def image_rule(slot, url)
    case slot
    when "background"
      "html:root[data-skin]{background-image:url(#{url});background-repeat:repeat;background-size:auto}\n"
    when "logo"
      "html:root[data-skin][data-mark] .banner .ruby{display:block;background:url(#{url}) center/contain no-repeat;margin:0 1.1cqw 0 0}\n"
    when "banner"
      "html:root[data-skin][data-banner] .banner{background-image:url(#{url});background-size:cover;background-position:center;background-repeat:no-repeat;background-blend-mode:normal}\n"
    when "read", "unread"
      "html[data-skin] .subject .#{slot}{background:url(#{url}) center/78% auto no-repeat}\n"
    when "category"
      "html[data-skin] .category-glyph{background:url(#{url}) center/contain no-repeat}html[data-skin] .category-glyph img{visibility:hidden}\n"
    when "topic", "newtopic"
      state = slot == "topic" ? "read" : "unread"
      "html[data-skin] .list .subject .#{state}{background:url(#{url}) center/contain no-repeat}\n"
    when "locked", "pinned", "poll"
      badge = { "locked" => "lock", "pinned" => "pin", "poll" => "poll" }.fetch(slot)
      "html[data-skin] .list[data-topic-kind=#{slot}] .subject .pixel,html[data-skin] .discussion-#{badge}{background:url(#{url}) center/contain no-repeat}\n"
    end
  end
end
