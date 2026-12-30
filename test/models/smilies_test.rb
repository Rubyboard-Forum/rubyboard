require "test_helper"

class SmiliesTest < ActiveSupport::TestCase
  test "each shortcut renders its own accessible face in both formats" do
    assert_equal 173, Smilies::NAMES.size
    text = Smilies::NAMES.keys.join(" ")
    %w[markdown bbcode].each do |mode|
      icons = Nokogiri::HTML5.fragment(PostMarkup.render(text, mode)).css(".smiley")
      assert_equal Smilies::NAMES.keys, icons.map { |icon| icon["title"] }
      assert_equal Smilies::NAMES.values, icons.map { |icon| icon["aria-label"] }
      assert_equal 173, icons.map { |icon| icon["class"] }.uniq.size
      assert_equal text, PostMarkup.excerpt(text, mode)
    end
  end

  test "shortcuts in code, URLs, plaintext and ordinary words are literal" do
    [["https://example.com/:D `:-)` abc:Dabc", "markdown"],
     ["[code]:-)[/code] https://example.com/:D abc:Dabc", "bbcode"],
     [":)) :P", "plain"]].each do |text, mode|
      assert_empty Nokogiri::HTML5.fragment(PostMarkup.render(text, mode)).css(".smiley")
    end
  end
end
