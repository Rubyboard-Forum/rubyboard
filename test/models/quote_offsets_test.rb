require "test_helper"

class QuoteOffsetsTest < ActiveSupport::TestCase
  test "named quotes use byte positions in source order, including nested quotes" do
    prefix = "Año 📻\r\n"
    outer = '[QUOTE="Márta"]Réponse '
    inner = "[quote=晃]月[/quote][/quote]\n"
    body = prefix + outer + inner + "[b][quote='Sofía']Sí[/quote][/b]"
    assert_equal [prefix.bytesize, (prefix + outer).bytesize, (prefix + outer + inner + "[b]").bytesize],
      PostMarkup.quote_offsets(body, "bbcode")
    %w[plain markdown unknown].each { |markup| assert_empty PostMarkup.quote_offsets(body, markup) }
  end

  test "opaque, anonymous, escaped and unparsed tokens have no offset" do
    source = <<~'TEXT'
      [quote]Anonymous[/quote][quote=""]Blank[/quote]
      [code] [quote=Maple]Quoted[/quote] [/code]
      [url=https://example.com][quote=Maple]One[/quote][/url]
      \[quote=Maple]Two[/quote]
      > [quote=Maple]Three[/quote]
    TEXT
    assert_empty PostMarkup.quote_offsets(source, "bbcode")
  end

  test "an unfinished block rolls back even its valid children while preserving earlier quotes" do
    valid = "[quote=Maple]First issue[/quote]"
    ["[quote=Olmo]", "[b]#{valid}", "[quote=Maple]#{valid}[code]", "[b]" * 13 + valid].each do |broken|
      assert_equal [0], PostMarkup.quote_offsets(valid + broken, "bbcode")
    end
  end
end
