require "minitest/autorun"
require_relative "../../../lib/board_transfer"
require_relative "../../../lib/board_move"
require_relative "../../../lib/board_move/history_cipher"
require_relative "../../../lib/board_move/history_record"
require_relative "../../../lib/board_move/protected_post_file"

class ProtectedPostFileTest < Minitest::Test
  Codec = BoardMove::ProtectedPostFile
  Invalid = BoardMove::Invalid

  def setup
    @bytes = "\xff".b
    @file = { "type" => "attachment", "id" => 19, "post" => 81, "name" => "Held résumé 東京.pdf",
      "file" => Digest::SHA256.hexdigest(@bytes), "released" => true }
    @options = { bytes: @bytes, binding: "b" * 64, engine: "mybb18", origin: "c" * 32, post: 91 }
  end

  def stream(file = nil, **options)
    args = @options.merge(options)
    file ||= @file.merge("file" => args[:bytes].is_a?(String) ? Digest::SHA256.hexdigest(args[:bytes]) : @file["file"])
    Codec.each_record(file, **args)
  end

  def change(row, data)
    row.merge("data" => row.fetch("data").merge(data))
  end

  def test_sealed_maximum_size_stream_and_held_return
    binary = (0..255).to_a.pack("C*") * (Codec::MAX_BYTES / 256)
    digest = Digest::SHA256.hexdigest(binary)
    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    verifier = Codec::Verifier.new(engine: @options[:engine])
    count = 0
    restored = stream(bytes: binary).lazy.map do |row|
      count += 1
      assert_operator JSON.generate(row).bytesize, :<=, 600 * 1024
      assert_equal({ "post" => 91 }, row.fetch("original"))
      assert_equal ["post_files", 19, 91, 0], row.values_at("table", "id", "post", "time")
      refute row.key?("member")
      refute row.key?("expires")
      context = ["test", count]
      token = cipher.seal(row, context)
      refute_includes token, @file.fetch("name")
      decoded = cipher.open(token, context)
      assert_nil verifier.accept(decoded)
      decoded
    end
    assert_equal 0, count
    completed = 0
    Codec.each_file(restored) do |head, bytes|
      completed += 1
      assert_equal binary, bytes
      assert_equal Encoding::BINARY, bytes.encoding
      assert_equal({ "binding" => @options[:binding], "name" => @file["name"], "released" => false,
        "size" => binary.bytesize, "sha256" => digest, "parts" => count - 1 }, head.fetch("data"))
    end
    assert verifier.finish!
    assert_equal 1, completed
    assert_equal Codec::MAX_PARTS + 1, count
    assert_equal true, @file["released"]
  end

  def test_distinct_origins_and_streaming_before_next_file
    output = []
    records = Enumerator.new do |out|
      stream(@file.merge("released" => false)).each { |row| out << row }
      assert_equal 1, output.size
      stream(origin: "a" * 32, bytes: "x" * Codec::PART_BYTES).each { |row| out << row }
    end
    Codec.each_file(records) do |head, bytes|
      assert_equal false, head.dig("data", "released")
      output << [head["origin"], bytes.bytesize]
    end
    assert_equal [["c" * 32, 1], ["a" * 32, Codec::PART_BYTES]], output
    assert_empty Codec.each_file([]).to_a
  end

  def test_strict_row_references_and_metadata
    head, part = stream.to_a
    assert_same head, Codec.validate!(head)
    assert_same part, Codec.validate!(part)
    assert_same head, BoardMove::HistoryRecord.validate!(head)
    assert_same part, BoardMove::HistoryRecord.validate!(part)
    [nil, [], {}, head.reject { |key, _| key == "post" }, head.merge("member" => 3), head.merge("expires" => 4),
      head.merge("original" => { "post" => 81 }), head.merge("original" => { "post" => 91.0 }),
      head.merge("id" => 0), head.merge("post" => 2**63), head.merge("id" => 19.0), head.merge("engine" => "rubyboard"),
      head.merge("table" => "attachments"), head.merge("kind" => "attachment"), head.merge("time" => 0.0),
      head.merge("origin" => "z" * 32), head.merge("data" => [])].each do |bad|
      assert_raises(Invalid) { Codec.validate!(bad) }
    end
    { "extra" => 1, "name" => "", "released" => true, "size" => 0, "parts" => 2,
      "binding" => "A" * 64, "sha256" => "a" * 63 }.each do |key, value|
      assert_raises(Invalid) { Codec.validate!(change(head, key => value)) }
    end
    { "extra" => 1, "head" => "a", "index" => -1, "payload" => "A===" }.each do |key, value|
      assert_raises(Invalid) { Codec.validate!(change(part, key => value)) }
    end
    ["", "/x==", "/w==\n", "A" * (4 + Codec::PART_BYTES / 3 * 4)].each do |payload|
      assert_raises(Invalid) { Codec.validate!(change(part, "payload" => payload)) }
    end
    reordered = head.merge("data" => head.fetch("data").to_a.reverse.to_h)
    assert_equal [[reordered, @bytes]], Codec.each_file([reordered, part]).to_a
  end

  def test_rejects_bad_inputs_before_emission
    [{ bytes: "" }, { bytes: nil }, { bytes: "x" * (Codec::MAX_BYTES + 1) }, { binding: nil }, { binding: "\xff" },
      { binding: "b" * 65 }, { binding: "B" * 64 }, { engine: "rubyboard" }, { origin: "c" * 31 },
      { post: 0 }, { post: "91" }].each do |options|
      assert_raises(Invalid) { stream(**options).each { flunk "Invalid attachment emitted" } }
    end
    [{ "file" => "0" * 64 }, { "type" => "mail_file" }, { "name" => "Held\0text" }, { "post" => 0 },
      { "name" => "\xff" }, { "name" => "a".encode("UTF-16LE") }, { "name" => "é" * 513 },
      { "released" => nil }, { "released" => "false" }, { "comment" => "unexpected data" }].each do |fields|
      error = assert_raises(Invalid) { stream(@file.merge(fields)).to_a }
      refute_includes error.message, "Held résumé"
    end
    invalid = @file.reject { |key, _| key == "file" }
    assert_raises(Invalid) { stream(invalid).to_a }
    longest = "é" * 512
    assert_equal longest, stream(@file.merge("name" => longest)).first.dig("data", "name")
  end

  def test_source_file_metadata_is_private_signed_and_independent_of_display_label
    bytes = "x" * (Codec::PART_BYTES + 1)
    source = { "filename" => "../Original résumé 東京.pdf", "uploaded" => 0, "comment" => "Original <b>caption</b> &amp;\n" }
    file = @file.merge("file" => Digest::SHA256.hexdigest(bytes), "downloads" => 75, "source_file" => source)
    records = stream(file, bytes: bytes).to_a
    assert_equal 3, records.size
    head, restored = Codec.each_file(records).to_a.first
    assert_equal bytes, restored
    assert_equal false, head.dig("data", "released")
    assert_equal @file["name"], head.dig("data", "name")
    assert_equal 75, head.dig("data", "downloads")
    assert_equal source, Codec.source_file(head.fetch("data"))
    assert_equal source, JSON.parse(head.dig("data", "source_file"))
    assert head.dig("data", "source_file").is_a?(String)
    assert_nil Codec.source_file(stream.first.fetch("data"))
    reordered = stream(file.merge("source_file" => source.to_a.reverse.to_h), bytes: bytes).to_a
    assert_equal records, reordered

    changed = stream(file.merge("source_file" => source.merge("comment" => "Different caption")), bytes: bytes).to_a
    assert_raises(Invalid) { Codec.each_file([changed.first, *records.drop(1)]).to_a }
    stripped = head.merge("data" => head.fetch("data").except("source_file"))
    assert_raises(Invalid) { Codec.each_file([stripped, *records.drop(1)]).to_a }
    changed_count = change(head, "downloads" => 74)
    assert_raises(Invalid) { Codec.each_file([changed_count, *records.drop(1)]).to_a }
    legacy = stream(file.except("source_file"), bytes: bytes).to_a
    assert_nil Codec.source_file(legacy.first.fetch("data"))
    assert_equal [[legacy.first, bytes]], Codec.each_file(legacy).to_a
    assert_raises(Invalid) { Codec.each_file([head, *legacy.drop(1)]).to_a }

    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    token = cipher.seal(head, ["fixture", 1])
    [source["filename"], source["comment"]].each { |text| refute_includes token, text }
    assert_equal source, Codec.source_file(cipher.open(token, ["fixture", 1]).fetch("data"))
  end

  def test_source_metadata_bounds_and_strict_json_decoding
    invalid_sources = [nil, [], {}, { "unknown"=>1 }, { "uploaded"=>-1 }, { "uploaded"=>2**32 },
      { "uploaded"=>"1" }, { "filename"=>"" }, { "filename"=>"x"*8193 }, { "filename"=>"private\0name" },
      { "filename"=>"\xff" }, { "comment"=>"x"*65_536 }, { "comment"=>"private\0comment" }]
    invalid_sources.each do |invalid|
      error = assert_raises(Invalid) { stream(@file.merge("source_file" => invalid)).to_a }
      refute_includes error.message, "private"
    end
    head = stream(@file.merge("source_file" => { "comment" => "" })).first
    invalid_headers = [nil, {}, [], "", "[]", "{}", "not json", '{"uploaded":1,"uploaded":2}',
      '{"comment":{"nested":"bad"}}', '{"comment":"\u0000"}', '{"secret":"private value"}',
      "x" * (Codec::MAX_SOURCE_FILE_JSON + 1)]
    invalid_headers.each do |encoded|
      error = assert_raises(Invalid) { Codec.validate!(change(head, "source_file" => encoded)) }
      refute_includes error.message, "private value"
    end
    # Worst-case valid JSON escapes still fit the historical record limit.
    source = { "filename" => "\x01" * 8192, "comment" => "\x02" * 65_535, "uploaded" => 2**32 - 1 }
    records = stream(@file.merge("source_file" => source)).to_a
    assert_operator JSON.generate(records.first).bytesize, :<=, 600 * 1024
    assert_equal source, Codec.source_file(records.first.fetch("data"))
    assert_equal [[records.first, @bytes]], Codec.each_file(records).to_a
  end

  def test_missing_repeated_reordered_or_wrong_parts
    head, first, last = stream(bytes: "x" * (Codec::PART_BYTES + 1)).to_a
    [[first], [head], [head, first], [head, last, first], [head, first, first, last],
      [head, first, head, last], [head, first, change(last, "payload" => "eXk=")],
      [head, first, change(last, "payload" => "eQ==")]].each do |bad|
      assert_raises(Invalid) { Codec.each_file(bad) { flunk "Unverified bytes returned" } }
    end
    complete = [head, first, last]
    assert_raises(Invalid) { Codec.each_file(complete * 2).to_a }
    assert_raises(Invalid) { Codec.each_file(complete + [last]).to_a }
  end

  def test_identical_payloads_cannot_cross_files_posts_engines_or_bindings
    head, part = stream.to_a
    [{ origin: "d" * 32 }, { post: 92 }, { engine: "phpbb33" }, { binding: "e" * 64 }].each do |options|
      different = stream(**options).to_a.last
      assert_raises(Invalid) { Codec.each_file([head, different]).to_a }
    end
    [{ "id" => 20 }, { "name" => "Other" }].each do |changes|
      other = stream(@file.merge(changes)).first
      assert_raises(Invalid) { Codec.each_file([other, part]).to_a }
    end
    assert_raises(Invalid) { Codec.each_file([head, part.merge("post" => 92, "original" => { "post" => 92 })]).to_a }
    changed = ->(row) { row.merge("post" => 92, "original" => { "post" => 92 }) }
    assert_raises(Invalid) { Codec.each_file([changed.call(head), changed.call(part)]).to_a }
  end

  def test_store_verification_requires_contiguous_complete_records_and_expected_engine
    head, part = stream.to_a
    unrelated = { "kind" => "revision" }
    verifier = Codec::Verifier.new(engine: @options[:engine])
    [unrelated, head, part, unrelated].each { |row| assert_nil verifier.accept(row) }
    assert verifier.finish!
    assert_raises(Invalid) { Codec::Verifier.new(engine: "smf21").accept(head) }
    [[head], [part], [head, unrelated, part], [head, part, head, part],
      [head, change(part, "payload" => "AA==")]].each do |rows|
      check = Codec::Verifier.new
      assert_raises(Invalid) do
        rows.each { |row| check.accept(row) }
        check.finish!
      end
    end
  end
end
