require "test_helper"

class LegacyMarkupTest < ActiveSupport::TestCase
  test "source quote metadata becomes an author while nested quotes and examples survive" do
    {
      "smf21" => "[quote author=Renée link=topic=3.msg4#msg4 date=12345678]",
      "phpbb33" => '[quote="Renée" post_id=4 time=12345678 user_id=3]',
      "mybb18" => "[quote='Renée' pid='4' dateline='12345678']"
    }.each do |engine, header|
      body = "#{header}日本語[quote]á[/quote][/quote]\n[code]#{header}<i>[/quote][/code]\n<script>hi</script>"
      source = BoardMove::LegacyMarkup.normalize(body, engine)
      assert_includes source, "[code]#{header}<i>[/quote][/code]"
      html = Nokogiri::HTML5.fragment(PostMarkup.render(source, "bbcode"))
      assert_equal "Renée", html.at_css("blockquote cite").text
      assert_equal "á", html.at_css("blockquote blockquote").text
      assert_empty html.css("script, i")
      assert_includes html.text, "<script>hi</script>"
    end
  end

  test "stock bare and double-quoted names keep exact UTF-8 header positions" do
    {
      "phpbb33" => ["[quote=Renée post_id=4 time=123 user_id=3]", "[quote author='John Smith' time=111 post_id=5]"],
      "mybb18" => [%q{[quote="Renée" pid='4' dateline='123']}, %q{[quote="John Smith" pid='5' dateline='111']}],
      "smf21" => ["[quote author=Renée link=msg=4 date=123]", "[quote author=John Smith link=topic=3.msg5#msg5 date=111]"]
    }.each do |engine, (first, last)|
      source = "山 #{first}Abc[/quote] É #{last}Two[/quote]"
      offsets = []
      result = BoardMove::LegacyMarkup.normalize(source, engine) { |before, after| offsets << [before, after] }
      assert_equal "山 [quote=Renée]Abc[/quote] É [quote=John Smith]Two[/quote]", result
      assert_equal [[4, 4], [source.b.index(last.b), result.b.index("[quote=John")]], offsets
    end
    source = %q{[quote="O'Neil" pid='87' dateline='1700000000']Yes[/quote]}
    assert_equal "[quote=O'Neil]Yes[/quote]", BoardMove::LegacyMarkup.normalize(source, "mybb18")
  end

  test "literal examples, missing closing code tags and other formats are preserved" do
    source = "\\[quote author=Ana]literal[/quote]\n[code][quote author=Ana]"
    assert_equal source, BoardMove::LegacyMarkup.normalize(source, "smf21")
    assert_equal source, BoardMove::LegacyMarkup.normalize(source, "rubyboard")
  end
end
