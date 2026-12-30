class PostThanksController < ApplicationController
  before_action :require_member

  def update
    change(adding: true)
  end

  def destroy
    change(adding: false)
  end

  private

  def change(adding:)
    post = PostThank.change!(current_member, params[:post_id], adding: adding)
    redirect_to helpers.post_link(post), status: :see_other
  end
end
