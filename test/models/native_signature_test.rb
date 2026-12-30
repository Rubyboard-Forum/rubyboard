require "test_helper"
require "board_move/native_signature"

class NativeSignatureTest < ActiveSupport::TestCase
  class Destination
    Result = Struct.new(:rows)
    attr_accessor :charset, :length, :bytes, :setting, :smileys, :custom_code

    def initialize
      @charset, @length, @bytes = "utf8mb4", 65_535, 65_535
      @smileys, @custom_code = [], false
    end

    def table_names = %w[config settings smilies smileys mycode]

    def query(sql)
      rows = case sql
      when /information_schema.columns/ then [[length, bytes, charset]]
      when /SELECT `(?:code|find)`/ then smileys.map { |code| [code] }
      when /mycode WHERE active=1/ then custom_code ? [[1]] : []
      when /WHERE `(?:name|variable|config_name)`/ then setting ? [[setting]] : []
      else raise "Unexpected fixture query"
      end
      Result.new(rows)
    end
  end

  test "stock native text encodings round trip normal punctuation and Unicode" do
    text = "Café & bikes\nJohn's club"
    %w[phpbb30 phpbb31 phpbb32 phpbb33 smf20 smf21 mybb18].each do |engine|
      value, reason = BoardMove::NativeSignature.new(Destination.new, engine).encode(text)
      assert_nil reason, engine
      assert_equal(engine == "mybb18" ? text : CGI.escapeHTML(text), value, engine)
    end
  end

  test "unsafe values are omitted with an issue before reaching a native column" do
    ["<script>alert(1)</script>", "[img]a[/img]", "&#x3C;script", "https://example.invalid", "www.example.invalid",
      "someone@example.invalid", "example.invalid/path", "192.0.2.1", "mailto:a@example.invalid", "Smile :)", "hi\0there",
      "/me action", "hi\n/slap someone", "x" * 65_536].each do |text|
      value, reason = BoardMove::NativeSignature.new(Destination.new, "smf21").encode(text)
      assert_equal "", value
      assert reason.end_with?("omitted")
    end
  end

  test "maximum text and line policy, destination charset and custom native syntax" do
    fixture = Destination.new
    fixture.setting = "1,20,1:"
    assert BoardMove::NativeSignature.new(fixture, "smf20").encode("One\nTwo").last.include?("limits")
    assert BoardMove::NativeSignature.new(fixture, "smf20").encode("x" * 21).last.include?("limits")
    fixture.setting = "10"
    assert BoardMove::NativeSignature.new(fixture, "phpbb30").encode("x" * 11).last.include?("limits")
    assert_nil BoardMove::NativeSignature.new(fixture, "mybb18").encode("12345 67890").last
    fixture.setting = nil
    fixture.charset = "utf8mb3"
    assert BoardMove::NativeSignature.new(fixture, "phpbb30").encode("Festival 🎈").last.include?("column")
    fixture.charset = "utf8mb4"
    fixture.bytes = 8
    assert BoardMove::NativeSignature.new(fixture, "phpbb30").encode("Tea & cake").last.include?("column")
    fixture.bytes = 65_535
    fixture.smileys = ["sparkle\nshine"]
    assert BoardMove::NativeSignature.new(fixture, "mybb18").encode("Let's shine").last.include?("smiley")
    fixture.smileys = []
    fixture.custom_code = true
    assert BoardMove::NativeSignature.new(fixture, "mybb18").encode("Plain words").last.include?("custom MyCode")
  end

  test "large unbroken words and line runs remain representable at the portable limit" do
    fixture = Destination.new
    fixture.setting = "1,0,0:"
    signature = BoardMove::NativeSignature.new(fixture, "smf21")
    ["x" * 65_535, ("a-" * 32_767) + "x", ("\n" * 32_767) + ("x" * 32_768)].each do |text|
      assert_equal [text, nil], signature.encode(text)
    end
  end
end
