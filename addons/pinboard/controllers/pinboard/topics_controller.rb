module Pinboard
  class TopicsController < ApplicationController
    def index
      scope = Shelf.for(current_member)
      if params[:forum].present?
        @forum = Forum.visible_to(current_member).find(params[:forum].to_s)
        scope = scope.where(forum_id: @forum.id)
      end
      set_pagination(scope.count, per_page: 30)
      @pins = scope.offset(@offset).limit(@per_page)
    end
  end
end
