class Admin::ImportAccessComparisonsController < Admin::BaseController
  PER_PAGE = 15
  FILTERS = %w[all review wider].freeze

  def show
    @source = request.path_parameters.fetch(:source)
    raise ActiveRecord::RecordNotFound unless /\A[a-z0-9][a-z0-9_-]{0,39}\z/.match?(@source)
    @reader_query = params.fetch(:reader, "")
    @filter = params.fetch(:filter, "all")
    return head :bad_request unless valid_query?

    Forum.transaction do
      @comparison = ImportedAccessComparison.new(@source)
      @reader = @comparison.reader(@reader_query.strip)
      all = @comparison.entries(@reader).to_a
      @total = all.size
      @wider = all.count { |entry| entry.includes?("wider") }
      @review = all.count { |entry| entry.includes?("review") }
      selected = all.select { |entry| entry.includes?(@filter) }
      set_pagination(selected.size, per_page: PER_PAGE)
      @entries = selected.slice(@offset, PER_PAGE) || []
    end
  rescue ImportedAccessComparison::Incomplete
    @unavailable = true
    render :show, status: :unprocessable_content
  rescue ImportedAccessComparison::UnknownReader
    @unknown_reader = true
    render :show, status: :unprocessable_content
  end

  private

  def valid_query?
    (request.query_parameters.keys - %w[reader filter page]).empty? &&
      @reader_query.is_a?(String) && @reader_query.bytesize <= 100 && FILTERS.include?(@filter) &&
      (!params.key?(:page) || /\A[1-9]\d{0,9}\z/.match?(params[:page].to_s))
  end
end
