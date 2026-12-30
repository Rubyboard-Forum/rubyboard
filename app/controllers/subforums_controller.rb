class SubforumsController < ApplicationController
  before_action :require_staff
  before_action :load_parent

  def new
    @child = @forum.children.build
  end

  def create
    fields = params.expect(forum: [:name, :description, :access_mode])
    if params[:forum].key?(:access_mode) && !%w[inherit members groups staff].include?(fields[:access_mode])
      return head :unprocessable_content
    end
    @child = @forum.children.build(fields)
    @child.category_id = @forum.category_id
    if @child.save
      redirect_to @child, notice: t("member_forms.subforum_created"), status: :see_other
    else
      render :new, status: :unprocessable_content
    end
  end

  private

  def load_parent
    @forum = Forum.find(params[:forum_id])
  end
end
