class SavedSearchesController < ApplicationController
  before_action :require_member

  def index
    @saved_searches = SavedSearch.where(member: current_member).order(id: :desc).to_a
    @readable = Forum.visible_to(current_member).where(id: @saved_searches.map(&:forum_id)).index_by(&:id)
  end

  def show
    @saved_search = SavedSearch.available_to(current_member).find(params[:id])
    filters = @saved_search.filters.merge(page: params[:page])
    filters[:view] = params[:view] if params[:view].present?
    prepare_search(filters)
    render "boards/search"
  end

  def create
    fields = params[:saved_search]
    return head :bad_request unless fields.is_a?(ActionController::Parameters)
    limits = { q: 100, author: 24, forum_id: 19, from: 10, to: 10 }
    filters = fields.slice(*limits.keys)
    filters[:view] = "topics" if fields[:view] == "topics"
    unless limits.all? { |key, max| !filters.key?(key) || (filters[key].is_a?(String) && filters[key].size <= max) }
      return head :unprocessable_content
    end

    @search_name = fields[:name].is_a?(String) ? fields[:name] : ""
    prepare_search(filters)
    saved = SavedSearch.store!(current_member, @search_name, @search)
    redirect_to saved_search_path(saved), notice: t("member_forms.search_saved"), status: :see_other
  rescue ActiveRecord::RecordInvalid => error
    flash.now[:alert] = error.record.errors.full_messages.to_sentence
    render "boards/search", status: :unprocessable_content
  end

  def destroy
    SavedSearch.where(member: current_member).find(params[:id]).destroy!
    redirect_to saved_searches_path, notice: t("member_forms.search_deleted"), status: :see_other
  end

  private

  def prepare_search(filters)
    @search = PostSearch.new(current_member, filters)
    @query = @search.query
    @posts = @search.posts
    @forums = Forum.visible_to(current_member).order(:name)
  end
end
