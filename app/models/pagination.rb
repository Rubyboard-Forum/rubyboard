# All page numbers in links and forms start at one. Empty results still
# have a first page, and an old bookmark can outlive the last page.
class Pagination
  attr_reader :page, :pages, :offset

  # Only keep known, non-default page numbers when returning to a list.
  def self.return_pages(params, *keys)
    keys.each_with_object({}) do |key, result|
      number = params[key].to_s
      result[key] = number.to_i if number.match?(/\A[1-9][0-9]{0,8}\z/) && number.to_i > 1
    end
  end

  def initialize(total, per_page:, requested:, default: 1)
    @pages = [total.fdiv(per_page).ceil, 1].max
    number = requested.presence || default
    @page = number.to_s == "last" ? pages : number.to_s.to_i.clamp(1, pages)
    @offset = (page - 1) * per_page
  end
end
