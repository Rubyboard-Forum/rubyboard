require "test_helper"

class StaticErrorPagesTest < ActionDispatch::IntegrationTest
  PAGES = {
    "400" => "Bad request",
    "404" => "Page not found",
    "406-unsupported-browser" => "Browser not supported",
    "422" => "Request could not be processed",
    "500" => "Something went wrong"
  }.freeze

  test "public error pages provide accessible local recovery links" do
    PAGES.each do |name, heading|
      get "/#{name}.html"
      assert_response :success
      document = Nokogiri::HTML(response.body)
      assert_equal "en", document.at_css("html")["lang"]
      assert_equal heading, document.at_css("main h1").text
      assert_equal "noindex, nofollow", document.at_css('meta[name="robots"]')["content"]
      assert_equal "/", document.at_css("main a")["href"]
      assert_equal "/error-pages.css", document.at_css('link[rel="stylesheet"]')["href"]
      assert_empty document.css("script, style, [style], iframe")
    end

    get "/error-pages.css"
    assert_response :success
    assert_equal "text/css", response.media_type
  end
end
