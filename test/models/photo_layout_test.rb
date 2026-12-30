require "test_helper"

class PhotoLayoutTest < ActiveSupport::TestCase
  class Recorder
    attr_reader :rows
    def initialize = @rows = []
    def add(type, **data) = @rows << data.stringify_keys.merge("type" => type)
  end

  test "only the first standalone native placement outside protected text is carried" do
    tag = "[attachment=87]"
    text = "π #{tag}\r\n&#91;attachment=87]\n[b]\n#{tag}\n[/b]\n#{tag}\r\n#{tag}\n"
    offsets = text.b.to_enum(:scan, /#{Regexp.escape(tag)}/).map { [Regexp.last_match.begin(0), tag.bytesize, 87] }
    recorder = Recorder.new
    BoardMove::PhotoLayout.export(recorder, post: 9, text: text, placements: offsets.reverse, engine: "mybb18")
    assert_equal %w[inline_photo issue], recorder.rows.pluck("type")
    layout = BoardMove::PhotoLayout.new
    layout.add(recorder.rows.first)
    assert_equal({6 => 87}, layout.take(9, text, engine: "mybb18"))
    layout.verify_complete!
  end

  test "the RubyBoard post format governs protected contexts in the standalone transfer" do
    marker = "{{photo:13}}"
    fence = "\x60\x60\x60"
    cases = [
      ["plain", "#{fence}ruby\n#{marker}", 2],
      ["markdown", "#{fence}ruby\n#{marker}\n#{fence}js\n#{marker}\n#{fence}\n#{marker}", 6],
      ["markdown", " #{fence}\n#{marker}", 2],
      ["markdown", "[quote]\n#{marker}\n[/quote]", 2],
      ["bbcode", "[b][i]\n#{marker}\n[/i][/b]\n#{marker}", 4],
      ["bbcode", "[code]\n[quote]\n#{marker}\n[/code]\n#{marker}", 5],
      ["bbcode", "> [quote]\n#{marker}", 2],
      ["bbcode", "\\[code]\n#{marker}", 2]
    ]
    cases.each do |markup, text, number|
      placements = PostMarkup.photo_placements(text, markup).map { |offset, id| [offset, marker.bytesize, id] }
      recorder = Recorder.new
      BoardMove::PhotoLayout.export(recorder, post: 4, text: text, placements: placements, engine: "rubyboard", markup: markup)
      layout = BoardMove::PhotoLayout.new
      layout.add(recorder.rows.sole)
      assert_equal({number => 13}, layout.take(4, text, engine: "rubyboard", markup: markup), text)
    end
  end

  test "a declaration cannot activate code in the PHP writer" do
    %w[bbcode markdown].each do |markup|
      prefix = markup == "bbcode" ? "[quote]" : "\x60\x60\x60"
      text = "#{prefix}\n{{photo:13}}\n"
      layout = BoardMove::PhotoLayout.new
      layout.add("type" => "inline_photo", "image" => 13, "post" => 4, "line" => 2,
        "body_sha256" => Digest::SHA256.hexdigest(text))
      assert_raises(BoardMove::Invalid) { layout.take(4, text, engine: "rubyboard", markup: markup) }
    end
  end
end
