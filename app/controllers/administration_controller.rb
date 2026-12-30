class AdministrationController < ApplicationController
  before_action :require_staff

  def index
    @categories = Category.in_board_order.to_a
    @branches = Forum.in_board_order.to_a.group_by { |forum| [forum.category_id, forum.parent_id] }
  end

  def create_category
    save(Category.new(params.expect(category: [:name, :icon])), "category_created")
  end

  def rename_category
    category = Category.find(params[:id])
    category.assign_attributes(params.expect(category: [:name, :icon]))
    save(category, "category_saved")
  end

  def create_forum
    category = Category.find(params[:id])
    fields = params.expect(forum: [:name, :description, :access_mode])
    # A supplied value discarded by strong parameters must fail validation.
    fields[:access_mode] = nil if params[:forum].key?(:access_mode) && !fields.key?(:access_mode)

    save(category.forums.build(fields), "forum_created")
  end

  def move_forum
    move(Forum.find(params[:id]))
  end

  def move_category
    move(Category.find(params[:id]))
  end

  private

  def save(record, notice_key)
    if record.save
      redirect_to administration_path(anchor: helpers.dom_id(record)),
        notice: t("administration.structure.#{notice_key}"), status: :see_other
    else
      @invalid = record
      index
      render :index, status: :unprocessable_content
    end
  end

  def move(record)
    return head :unprocessable_content unless %w[up down].include?(params[:direction])
    changed = record.move_in_board!(params[:direction])
    redirect_to administration_path(anchor: helpers.dom_id(record)), status: :see_other,
      notice: t(changed ? "administration.structure.order_saved" : "administration.structure.order_unchanged")
  end
end
