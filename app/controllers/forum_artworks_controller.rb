class ForumArtworksController < ApplicationController
  def show
    item = ForumArtwork.published.select(:id, :forum_id, :preview).find(params[:id])
    if item.forum_id && !forum_access.allowed?(item.forum, :read)
      raise ActiveRecord::RecordNotFound
    end
    no_store
    send_data item.preview, disposition: "inline", type: "image/png"
  end

  # The editor and the reader use the same local sprite classes. Generate
  # selectors from integer IDs only. No imported text or URL goes into CSS.
  def styles
    rules = ForumArtwork.smileys.pluck(:id).map do |id|
      ".smiley.board-face-#{id}{background:url(#{forum_artwork_path(id)}) center/contain no-repeat}"
    end
    no_store
    render plain: rules.join("\n"), content_type: "text/css"
  end
end
