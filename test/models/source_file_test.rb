require "test_helper"

class SourceFileTest < ActiveSupport::TestCase
  test "only known string keys and exact types with UTF-8 byte bounds are portable" do
    valid = [{ "uploaded" => 0 }, { "uploaded" => 4_294_967_295 }, { "filename" => "ñ" * 4096 },
      { "comment" => "" }, { "comment" => "稿" * 21_845 }, { "filename" => "x", "comment" => "&amp;\n", "uploaded" => 15 }]
    valid.each do |value|
      assert_same value, BoardMove::SourceFile.validate!(value)
      assert_same value, BoardMove::SourceFile.read("source_file" => value)
    end
    assert_nil BoardMove::SourceFile.read("file" => "a" * 64)
    invalid = [nil, false, 1, [], {}, { "name" => "x" }, { filename: "x" }, { "uploaded" => "0" },
      { "uploaded" => -1 }, { "uploaded" => 1.0 }, { "uploaded" => 2**32 }, { "filename" => "" },
      { "filename" => "ñ" * 4096 + "a" }, { "comment" => "å" * 32_768 }, { "comment" => nil },
      { "filename" => "bad\0name" }, { "comment" => "text\0" }, { "comment" => "\xFF".force_encoding("UTF-8") },
      { "filename" => "ñ".encode("ISO-8859-1") }, { "comment" => "secret", "unknown" => true }]
    invalid.each do |value|
      error = assert_raises(BoardMove::Invalid) { BoardMove::SourceFile.read("source_file" => value) }
      assert_equal "Invalid source file metadata", error.message
    end
  end

  test "optional header fields preserve the exact legacy key set and reject explicitly invalid values" do
    keys = %w[name file downloads].freeze
    assert_same keys, BoardMove::SourceFile.header_fields({}, keys)
    assert_equal keys + ["source_file"], BoardMove::SourceFile.header_fields({ "source_file" => { "comment" => "" } }, keys)
    [nil, {}, { "uploaded" => -1 }].each do |bad|
      assert_raises(BoardMove::Invalid) { BoardMove::SourceFile.header_fields({ "source_file" => bad }, keys) }
    end
  end
end
