class Admin::SpamTestsController < Admin::BaseController
  AUTHORS = %w[established first recent].freeze

  def show
    @author = "established"
  end

  def create
    # Never use the query string, a flash message or a draft for a sample.
    input = request.request_parameters["spam_sample"]
    raise ActionController::BadRequest unless input.is_a?(Hash)
    @title = input.fetch("title", "")
    @body = input["body"]
    @author = input["author"]
    unless @title.is_a?(String) && @body.is_a?(String) && AUTHORS.include?(@author)
      raise ActionController::BadRequest
    end
    @body = @body.gsub(/\r\n?/, "\n")
    if @title.length > 120 || @title.match?(/[\r\n\0]/) || @body.blank? || @body.length > 10_000 || @body.include?("\0")
      @error = t("spam_test.invalid")
      @body = @body.first(10_000).delete("\0")
      @title = @title.first(120).delete("\r\n\0")
      return render :show, status: :unprocessable_content
    end

    @settings = SpamSetting.current
    @newcomer = @author != "established" && @settings.newcomer_activity?(Time.current) { @author == "first" ? 0 : 1 }
    @first_review = @author == "first" && board_config.review_first_post?
    @matches = SpamProtection.each_post_match(@settings, [@body, @title], newcomer: @newcomer).to_h
    @body_links = PostingPolicy.link_count(@body)
    @total_links = @body_links + PostingPolicy.link_count(@title)
    @outcome = if board_config.read_only?
      "read_only"
    elsif PostingPolicy.exceeds_link_limit?(@body, board_config)
      "over_limit"
    elsif @matches.any?
      "flagged"
    elsif @first_review
      "first"
    else
      "clear"
    end
    render :show
  end
end
