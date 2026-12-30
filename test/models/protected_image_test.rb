require "minitest/autorun"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/history_cipher"
require_relative "../../lib/board_move/history_record"

class ProtectedImageTest < Minitest::Test
  Codec = BoardMove::ProtectedImage
  Invalid = BoardMove::Invalid

  def setup
    @fields = { kind: "image", id: 8, owner: 23, bytes: "\xff".b,
      engine: "phpbb33", origin: "c" * 32, rendered: "a" * 64, binding: "b" * 64 }
  end

  def stream(**options)
    Codec.each_record(**@fields.merge(options))
  end

  def change(row, data)
    row.merge("data" => row.fetch("data").merge(data))
  end

  def test_optional_caption_compares_the_written_label_without_discarding_the_original_text
    rows = stream(caption: "El río 🌲", rendered_caption: "El río.jpg").to_a
    head, bytes = Codec.each_image(rows).first
    assert_equal ["El río 🌲", "El río.jpg"], head.fetch("data").values_at("caption", "rendered_caption")
    assert_equal @fields[:bytes], bytes
    altered = change(head, "caption" => "Altered description")
    assert_raises(Invalid) { Codec.each_image([altered, *rows.drop(1)]).to_a }
    [nil, "", "\n", "x" * 251, "changed\u2029body", 123].each do |bad|
      assert_raises(Invalid) { stream(caption: bad, rendered_caption: "photo.jpg").to_a }
    end
    assert_raises(Invalid) { stream(kind: "avatar", owner: 8, caption: "source", rendered_caption: "rendered").to_a }
  end

  def test_maximum_payload_survives_sealed_history_in_bounded_segments
    original = Random.new(42).bytes(5 * 1024 * 1024)
    key = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    count = 0
    verifier = Codec::Verifier.new(engine: "phpbb33")
    rows = stream(bytes: original).lazy.map do |row|
      count += 1
      assert_equal({ "post" => 23 }, row["original"])
      assert_equal [8, 23, "phpbb33", @fields[:origin]], row.values_at("id", "post", "engine", "origin")
      refute row.key?("expires")
      assert_operator JSON.generate(row).bytesize, :<=, 600 * 1024
      sealed = key.seal(row, ["test", count])
      restored = BoardMove::HistoryRecord.validate!(key.open(sealed, ["test", count]))
      assert_nil verifier.accept(restored)
      restored
    end
    assert_equal 0, count
    head, bytes = Codec.each_image(rows).to_a.fetch(0)
    assert verifier.finish!
    assert_equal original, bytes
    assert_equal Encoding::BINARY, bytes.encoding
    assert_equal Codec::MAX_PARTS + 1, count
    assert_equal ["image", 8, 23, @fields[:rendered], @fields[:binding], original.bytesize,
      Digest::SHA256.hexdigest(original), count - 1], head["data"].values_at(*Codec::HEAD_FIELDS)
  end

  def test_independent_id_spaces_and_streaming_before_starting_the_next_image
    result = []
    records = Enumerator.new do |out|
      stream.each { |row| out << row }
      assert_equal 1, result.size
      stream(kind: "avatar", owner: 8, bytes: "y" * Codec::PART_BYTES).each { |row| out << row }
      stream(origin: "d" * 32).each { |row| out << row }
    end
    Codec.each_image(records) { |head, bytes| result << [head["original"], bytes.bytesize] }
    assert_equal [[{ "post" => 23 }, 1], [{ "member" => 8 }, Codec::PART_BYTES], [{ "post" => 23 }, 1]], result
    assert_empty Codec.each_image([]).to_a
  end

  def test_invalid_encoder_inputs_are_rejected_before_yield
    [{ kind: "avatar" }, { kind: "attachment" }, { bytes: "" }, { bytes: "x" * (5 * 1024 * 1024 + 1) },
      { bytes: 42 }, { engine: "rubyboard" }, { id: 0 }, { owner: nil }, { origin: "A" * 32 },
      { rendered: nil }, { binding: "z" * 64 }, { binding: "a" * 63 }].each do |options|
      assert_raises(Invalid) { stream(**options).each { flunk "Invalid original emitted" } }
    end
  end

  def test_rejects_noncanonical_header_and_part_shapes
    head, part = stream.to_a
    [head.except("post"), head.merge("member" => 8), head.merge("original" => { "post" => 24 }),
      head.merge("expires" => 1), head.merge("time" => 1), head.merge("table" => "attachments"),
      change(head, "kind" => "avatar"), change(head, "id" => 9), change(head, "owner" => 2),
      change(head, "size" => 0), change(head, "size" => Codec::MAX_BYTES + 1), change(head, "sha256" => ""),
      change(head, "parts" => 2), change(head, "extra" => "value"), change(part, "head" => "b"),
      change(part, "index" => -1), change(part, "payload" => "/x=="), change(part, "payload" => "/w==\n"),
      change(part, "payload" => "A" * (Codec::PART_BYTES / 3 * 4 + 4))].each do |bad|
      assert_raises(Invalid) { BoardMove::HistoryRecord.validate!(bad) }
      assert_raises(Invalid) { Codec.validate!(bad) }
    end
  end

  def test_mixed_or_reordered_segments_never_emit_unverified_bytes
    head, first, last = stream(bytes: "x" * (Codec::PART_BYTES + 1)).to_a
    [[first], [head], [head, first], [head, last, first], [head, first, first], [head, first, head],
      [head, first, change(last, "payload" => "eXk=")], [head, first, change(last, "payload" => "eQ==")],
      [head, first, last.merge("origin" => "d" * 32)]].each do |bad|
      assert_raises(Invalid) { Codec.each_image(bad) { flunk "Incomplete original returned" } }
    end
    assert_raises(Invalid) { Codec.each_image(stream.to_a * 2).to_a }
    [ { kind: "avatar", owner: 8 }, { id: 9 }, { owner: 10 }, { rendered: "c" * 64 },
      { binding: "d" * 64 }, { origin: "e" * 32 }, { engine: "mybb18" } ].each do |fields|
      other = stream(**fields).to_a.last
      assert_raises(Invalid) { Codec.each_image([stream.first, other]).to_a }
    end
  end

  def test_store_verifier_accepts_unrelated_rows_only_between_images
    head, part = stream.to_a
    unrelated = { "kind" => "moderation" }
    verifier = Codec::Verifier.new
    [unrelated, head, part, unrelated].each { |row| assert_nil verifier.accept(row) }
    assert verifier.finish!
    assert_raises(Invalid) { Codec::Verifier.new(engine: "smf21").accept(head) }
    [[head, unrelated], [head, part, head], [head], [part]].each do |rows|
      verifier = Codec::Verifier.new
      assert_raises(Invalid) do
        rows.each { |row| verifier.accept(row) }
        verifier.finish!
      end
    end
  end
end
