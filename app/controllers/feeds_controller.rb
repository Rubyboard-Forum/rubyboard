class FeedsController < ApplicationController
  def show
    # A signed-in subscriber gets exactly the same feed as a guest.
    @posts = Post.visible_to(nil).includes(:topic).order(id: :desc).limit(25)
    render formats: [:rss], layout: false, content_type: "application/rss+xml"
  end
end
