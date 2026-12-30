require "test_helper"

class PostRenderFlagsTest < ActiveSupport::TestCase
  Art = Struct.new(:id, :label)
  CUSTOM = { ":rain:" => Art.new(12, "Rain"), ":drip:" => Art.new(12, "Rain") }.freeze
  ADDRESSES = ["https://example.test/[:)]?q=:D#|:-P", "https://example.test/a#>:D<",
    "https://example.test/?x=[b]:)[/b]", "https://example.test/a?face=:rain:"].freeze

  test "disabled smileys suppress built-in and custom shortcuts while retaining automatic and explicit links" do
    %w[bbcode markdown].each do |markup|
      explicit = markup == "markdown" ? "[Label](https://example.test/explicit)" : "[url=https://example.test/explicit]Label[/url]"
      source = "Faces :) :-D :rain: :drip:\nhttps://example.test/auto\n#{explicit}"
      doc = fragment(source, markup, smileys_enabled: false)
      assert_empty doc.css(".smiley")
      assert_includes doc.text, "Faces :) :-D :rain: :drip:"
      assert_equal ["https://example.test/auto", "https://example.test/explicit"], doc.css("a").map { |anchor| anchor["href"] }
      assert_equal "Label", doc.css("a").last.text
      ordinary = fragment(source, markup)
      assert_equal 4, ordinary.css(".smiley").size
    end
  end

  test "disabled automatic links leave awkward URL fragments literal and do not turn fragments into faces or formatting" do
    %w[bbcode markdown].each do |markup|
      explicit = markup == "markdown" ? "[Label](https://example.test/explicit)" : "[url=https://example.test/explicit]Label[/url]"
      emphasis = markup == "markdown" ? "**https://example.test/a#:)**" : "[b]https://example.test/a#:)[/b]"
      source = "Before #{ADDRESSES.join(' ')}\n#{emphasis}\n#{explicit}\nStandalone :) :-D :rain:"
      doc = fragment(source, markup, auto_links_enabled: false)
      ADDRESSES.each { |address| assert_includes doc.text, address }
      assert_equal ["https://example.test/explicit"], doc.css("a").map { |anchor| anchor["href"] }
      assert_equal "https://example.test/a#:)", doc.css("strong").sole.text
      assert_equal %w[:) :-D :rain:], doc.css(".smiley").map { |node| node["title"] }
      both_off = fragment(source, markup, auto_links_enabled: false, smileys_enabled: false)
      assert_empty both_off.css(".smiley")
      ADDRESSES.each { |address| assert_includes both_off.text, address }
    end
  end

  test "literal plain text keeps old conventions and its optional custom art can be suppressed" do
    source = "https://example.test/#:rain: :rain: :)"
    ordinary = fragment(source, "plain")
    assert_equal [":rain:"], ordinary.css(".smiley").map { |node| node["title"] }
    assert_empty ordinary.css("a")
    off = fragment(source, "plain", smileys_enabled: false, auto_links_enabled: false)
    assert_equal source, off.text
    assert_empty off.css(".smiley, a")
    assert_equal source, PostMarkup.excerpt(source, "plain", smileys_enabled: false, auto_links_enabled: false)
  end

  test "explicit quote citations and protected photos still render with both switches off" do
    photo = ->(id, _) { ActionController::Base.helpers.tag.span("Photo #{id}", class: "inline-photo") }
    citation = ->(_, author) { ActionController::Base.helpers.link_to(author, "/posts/12") }
    source = "https://example.test/x#:)\n[quote=Writer]Quote :D[/quote]\n{{photo:123}}"
    doc = fragment(source, "bbcode", smileys_enabled: false, auto_links_enabled: false, inline_photo: photo, quote_link: citation)
    assert_equal "/posts/12", doc.at_css("blockquote cite a")["href"]
    assert_equal "Writer", doc.at_css("blockquote cite").text
    assert_includes doc.at_css("blockquote").text, "Quote :D"
    assert_equal "Photo 123", doc.at_css(".inline-photo").text
    assert_empty doc.css(".smiley")
    assert_equal 1, doc.css("a").size

    doc = fragment("https://example.test/path_1\n{{photo:123}}", "markdown", smileys_enabled: false, auto_links_enabled: false, inline_photo: photo)
    assert_equal "Photo 123", doc.at_css(".inline-photo").text
    assert_empty doc.css("a, .smiley")
  end

  test "disabled autolinking still honors visual-editor delimiter escaping and inert explicit image syntax" do
    markdown = "https://example.test/one\\_two#\\[face:)\\]\n![photo](https://example.test/photo.jpg)"
    doc = fragment(markdown, "markdown", auto_links_enabled: false)
    assert_includes doc.text, "https://example.test/one_two#[face:)]"
    assert_includes doc.text, "![photo](https://example.test/photo.jpg)"
    assert_empty doc.css("a, img, .smiley")
    bbcode = "https://example.test/?q=\\[:)]\n[img]https://example.test/photo.jpg[/img]"
    doc = fragment(bbcode, "bbcode", auto_links_enabled: false)
    assert_includes doc.text, "https://example.test/?q=[:)]"
    assert_includes doc.text, "[img]https://example.test/photo.jpg[/img]"
    assert_empty doc.css("a, img, .smiley")
  end

  private

  def fragment(source, markup, **options)
    Nokogiri::HTML5.fragment(PostMarkup.render(source, markup, smileys: CUSTOM, **options))
  end
end
