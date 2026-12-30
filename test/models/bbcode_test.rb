require "test_helper"

class BbcodeTest < ActiveSupport::TestCase
  def fragment(source)
    Nokogiri::HTML5.fragment(PostMarkup.render(source, "bbcode"))
  end

  test "nested formatting is case insensitive and leaves surrounding text alone" do
    doc = fragment("Fish & chips [B]with [i]vinegar[/i][/b] [s]salt[/s] [u]pepper[/u]")
    assert_equal "Fish & chips with vinegar salt pepper", doc.text
    assert_equal "vinegar", doc.at_css("strong em").text
    assert_equal "salt", doc.at_css("s").text
    assert_equal "pepper", doc.at_css("u").text
  end

  test "quotes and spoilers allow formatted content but treat captions as text" do
    doc = fragment('[quote="Ana & Jo"][quote]Hello[/quote][spoiler=<b>Answer</b>][i]Mint[/i][/spoiler][/quote]')
    assert_equal "Ana & Jo", doc.at_css("blockquote > cite").text
    assert_equal "Hello", doc.at_css("blockquote > blockquote").text
    assert_equal "<b>Answer</b>", doc.at_css("details > summary").text
    assert_empty doc.css("summary b")
    assert_equal "Mint", doc.at_css("blockquote details em").text
    assert_equal "Spoiler", fragment("[spoiler]Hidden[/spoiler]").at_css("summary").text
  end

  test "explicit and automatic links share URL checks, with plain labels" do
    doc = fragment('[url]https://example.org/a[/url] [url="https://example.org/b?i=1&j=2"]A & B[/url] https://example.org/c')
    assert_equal %w[https://example.org/a https://example.org/b?i=1&j=2 https://example.org/c], doc.css("a").map { |link| link["href"] }
    assert_equal "A & B", doc.css("a")[1].text
    assert_empty doc.css("a a")
    assert_equal "[b]plain[/b]", fragment("[url=https://example.org][b]plain[/b][/url]").at_css("a").text
  end

  test "no active HTML, unsafe links, inline images or embedded frames" do
    doc = fragment('<img src=x> [url=javascript:alert(1)]bad[/url] [url]data:text/plain,value[/url] [img]https://example.org/a.gif[/img] [iframe]x[/iframe]')
    assert_empty doc.css("img, iframe, script, a[href^='javascript:'], a[href^='data:']")
    assert_includes doc.text, "<img src=x>"
    assert_includes doc.text, "[img]https://example.org/a.gif[/img]"
    assert_includes doc.text, "bad"
  end

  test "code stays verbatim even around brackets, links and quotes" do
    body = "if a < b\n> [b]not bold[/b] :)\n  https://example.org\nend"
    doc = fragment("[code=ruby]#{body}[/CODE]")
    assert_equal body, doc.at_css("pre code").text
    assert_empty doc.css("pre strong, pre a, pre blockquote, pre .smiley")
    assert_equal "ruby", doc.at_css("pre")["title"]
  end

  test "nested and numbered lists use list markers only within the right list" do
    doc = fragment("[list]\n[*]One[*][b]Two[/b][list=1][*]First[*]Last[/list][/list]")
    assert_equal 2, doc.css("ul > li").size
    assert_equal "Two", doc.at_css("ul > li > strong").text
    assert_equal ["First", "Last"], doc.css("ul ol > li").map(&:text)
  end

  test "legacy composer quotations stay together and new text can use markup" do
    doc = fragment("Earlier\n> Robin wrote:\n> hello\n\n[b]Welcome[/b] :)")
    assert_equal ["Robin wrote:\nhello"], doc.css("blockquote").map(&:text)
    assert_equal "Welcome", doc.at_css("strong").text
    assert_equal 1, doc.css(".smiley").size
  end

  test "broken or unknown tags and excessive depth remain readable" do
    ["[i]open", "[b][i]crossed[/b][/i]", "[*]", "[other]ok[/other]", "[list]none[/list]", "[code]x",
     "[b]" * 1000 + "ok" + "[/b]" * 1000, "[" * 1000].each do |source|
      assert_equal source, fragment(source).text
    end
  end

  test "an unfinished tag leaves an earlier spoiler collapsed in excerpts" do
    source = "Café [spoiler]Hidden text[/spoiler] [b]unfinished"
    assert_equal "Hidden text", fragment(source).at_css("details").children.last.text
    assert_not_includes PostMarkup.excerpt(source, "bbcode"), "Hidden text"
    assert_includes fragment(source).text, "[b]unfinished"
  end
end
