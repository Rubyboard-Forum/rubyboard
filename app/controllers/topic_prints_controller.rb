class TopicPrintsController < ApplicationController
  layout "printable"

  # A browser can lay out an entire section at once without asking the server
  # to expand an unbounded archive of posts, quotes, and images.
  PER_SECTION = 50

  def show
    readable = Topic.visible_to(current_member)
    @topic = readable.find_by(id: params[:id])
    unless @topic
      destination = readable.find(TopicRedirect.find(params[:id]).topic_id)
      return redirect_to print_topic_path(destination), status: :found
    end

    @forum = @topic.forum
    @count = @topic.posts.count
    set_pagination(@count, per_page: PER_SECTION)
    @posts = @topic.posts.preload(:member).offset(@offset).limit(PER_SECTION).to_a
    @citations = PostCitation.for_page(@posts, current_member)
    @staff_edits = Post.staff_edited_ids(@posts)
    @images = PostImage.for_page(@posts)
    @photos = params[:photos] == "1" && (!current_member || current_member.show_images?)
    @poll = Poll.find_by(topic: @topic) if @page == 1
    @votes = @poll.results if @poll
  end
end
