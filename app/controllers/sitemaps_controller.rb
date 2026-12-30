class SitemapsController < ApplicationController
  before_action :require_public_index, except: :robots

  def robots
    # Readers that honour noindex need to see the response carrying it.
    text = +"User-agent: *\nDisallow:\n"
    text << "Sitemap: #{sitemap_url}\n" if board_config.allow_public_index?
    render plain: text
  end

  def show
    @sitemap = PublicSitemap.new
    render formats: [:xml], layout: false
  end

  def part
    @section = params.fetch(:section)
    page = params.fetch(:number).to_i
    @include_index = @section == "forums" && page == 1
    @ids = PublicSitemap.new.ids(@section, page)
    render formats: [:xml], layout: false
  end

  private

  def require_public_index
    head :not_found unless board_config.allow_public_index?
  end
end
