require "test_helper"

class PostMarkupTest < ActiveSupport::TestCase
  def fragment(source, format = "markdown")
    Nokogiri::HTML5.fragment(PostMarkup.render(source, format))
  end

  test "legacy text has only the original quote convention" do
    body = "**literal** [b]bold[/b] :) <b>HTML</b> https://example.net"
    doc = fragment("#{body}\n> a quote", "plain")
    assert_equal ["a quote"], doc.css("blockquote").map(&:text)
    assert_empty doc.css("b, strong, a, .smiley")
    assert_includes doc.text, body
    assert_equal body, fragment(body, "unknown").text
  end

  test "markdown handles emphasis, headings, lists, literal escapes and filenames" do
    doc = fragment(<<~TEXT)
      ## Packing list
      - **Roll of *film***
      - ~~Tripod~~
      1. _Meter_
      2. __Lens__
      > Take notes
      > Every time
      scan_001_final.jpg
      \\*stars\\*
    TEXT
    assert_equal "Packing list", doc.at_css("h4").text
    assert_equal "film", doc.at_css("ul strong em")&.text
    assert_equal "Tripod", doc.at_css("li s").text
    assert_equal %w[Meter Lens], doc.css("ol li").map(&:text)
    assert_equal "Take notes\nEvery time", doc.at_css("blockquote").text
    assert_includes doc.text, "scan_001_final.jpg"
    assert_includes doc.text, "*stars*"
  end

  test "code is literal with whitespace, HTML, spoilers and smilies intact" do
    code = "  puts '<b>**hello**</b>'\n  ||answer|| :) https://example.org/"
    doc = fragment("`inline **code**`\n```ruby\n#{code}\n```")
    assert_equal "inline **code**", doc.at_css("code").text
    assert_equal code, doc.at_css("pre code").text
    assert_equal "ruby", doc.at_css("pre")["title"]
    assert_empty doc.css("strong, b, a, .smiley, details")
  end

  test "autolinks, label escaping and links inside spoilers" do
    doc = fragment("Fish [A & B](https://example.net/a?x=1&y=2) http://example.com. ||https://example.net/private||")
    assert_equal ["https://example.net/a?x=1&y=2", "http://example.com", "https://example.net/private"], doc.css("a").map { |a| a["href"] }
    assert_equal "A & B", doc.at_css("a").text
    assert_equal "https://example.net/private", doc.at_css("details a").text
    doc.css("a").each { |a| assert_includes a["rel"].split, "ugc" }
  end

  test "only absolute HTTP and HTTPS links with a host are active" do
    ["javascript:bad", "data:text/html,test", "file:///tmp/item", "//untrusted.example",
     "/relative", "https://member:secret@example.net", "https://", "mailto:a@example.com",
     "https:\\example.net", "https://example.net/%zz"].each do |url|
      assert_empty fragment("[test](#{url})").css("a"), url
      assert_empty fragment("[url=#{url}]test[/url]", "bbcode").css("a"), url
    end
  end

  test "literals and invalid markup cannot add active elements or attributes" do
    source = '<script>x</script><img src=x onerror=bad><svg><a onfocus=bad>link</a></svg>' \
             '<style>p {display:none}</style><iframe src="https://example.org"></iframe>' \
             '![photo](https://example.org/r.jpg) **</strong>**'
    PostMarkup::FORMATS.each_key do |format|
      doc = fragment(source, format)
      assert_empty doc.css("script,img,svg,style,iframe,[style],[onerror],[onfocus],form")
      assert_includes doc.text, "<script>x</script>"
    end
  end

  test "a spoiler stays collapsed and out of quote and search excerpts" do
    ["Start ||**secret**|| end :)", "Start [spoiler=Result]secret[/spoiler] end :)"].zip(%w[markdown bbcode]).each do |source, format|
      doc = fragment(source, format)
      assert doc.at_css("details.spoiler summary")
      assert_empty doc.css("details[open]")
      excerpt = PostMarkup.excerpt(source, format)
      assert_not_includes excerpt, "secret"
      assert_includes excerpt, "[Spoiler]"
      assert_includes excerpt, ":)"
    end
  end

  test "smilies use local icons with text alternatives, no requests to external hosts" do
    doc = fragment(":) ;-) :D :P :( :o")
    assert_equal %w[Smile Wink Grin Tongue Sad Surprise], doc.css("span[role=img]").map { |node| node["aria-label"] }
    assert_empty doc.css("[src]")
    assert_empty fragment("12:30 user:Dname").css(".smiley")
  end
end
