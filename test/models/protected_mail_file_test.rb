require "minitest/autorun"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/history_cipher"
require_relative "../../lib/board_move/history_record"
require_relative "../../lib/board_move/protected_mail_file"

class ProtectedMailFileTest < Minitest::Test
  Codec = BoardMove::ProtectedMailFile
  Invalid = BoardMove::Invalid

  def setup
    @file = { "type" => "mail_file", "id" => 21, "mail" => 81, "time" => 17,
      "name" => "Private résumé 東京.pdf", "comment" => "Notes 🗂", "released" => true }
    @options = { bytes: "\xff".b, binding: JSON.generate("parent" => "Private 切手"),
      engine: "smf21", origin: "c" * 32, sender: 3, expires: 401 }
  end

  def stream(file = @file, **options)
    Codec.each_record(file, **@options.merge(options))
  end

  def change(row, data)
    row.merge("data" => row.fetch("data").merge(data))
  end

  def test_sealed_maximum_size_stream_and_held_return
    binary = (0..255).to_a.pack("C*") * (16 * 1024 * 1024 / 256)
    hash = Digest::SHA256.hexdigest(binary)
    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    count = 0
    verifier = Codec::Verifier.new
    restored = stream(@file.merge("file" => hash), bytes: binary).lazy.map do |row|
      count += 1
      assert_operator JSON.generate(row).bytesize, :<=, 600 * 1024
      assert_equal({ "member" => 3 }, row.fetch("original"))
      assert_equal ["mail_files", 21, 3, 0, 401], row.values_at("table", "id", "member", "time", "expires")
      context = ["test", count]
      decoded = cipher.open(cipher.seal(row, context), context)
      assert_nil verifier.accept(decoded)
      decoded
    end
    assert_equal 0, count
    completed = 0
    Codec.each_file(restored) do |head, bytes|
      completed += 1
      assert_equal binary, bytes
      assert_equal Encoding::BINARY, bytes.encoding
      data = head.fetch("data")
      assert_equal @file.values_at("name", "comment", "time", "mail"), data.values_at("name", "comment", "time", "mail")
      assert_equal [hash, binary.bytesize, count - 1, @options[:binding], false],
        data.values_at("sha256", "size", "parts", "binding", "released")
    end
    assert verifier.finish!
    assert_equal 1, completed
    assert_equal Codec::MAX_PARTS + 1, count
    assert_equal true, @file["released"]
  end

  def test_distinct_origins_and_streaming_before_next_file
    file = @file.except("time", "comment").merge("released" => false)
    output = []
    records = Enumerator.new do |out|
      stream(file).each { |row| out << row }
      assert_equal 1, output.size
      stream(file, origin: "b" * 32, bytes: "x" * Codec::PART_BYTES).each { |row| out << row }
    end
    Codec.each_file(records) do |head, bytes|
      assert_equal [nil, nil, false], head.fetch("data").values_at("comment", "time", "released")
      output << [head["origin"], bytes.bytesize]
    end
    assert_equal [["c" * 32, 1], ["b" * 32, Codec::PART_BYTES]], output
    assert_empty Codec.each_file([]).to_a
  end

  def test_strict_row_references_and_metadata
    head, part = stream.to_a
    assert_same head, Codec.validate!(head)
    assert_same part, Codec.validate!(part)
    [nil, [], {}, head.except("member"), head.merge("post" => 3), head.merge("original" => { "member" => 2 }),
      head.merge("id" => 0), head.merge("engine" => "rubyboard"), head.merge("table" => "attachments"),
      head.merge("kind" => "mail_file"), head.merge("time" => 1), head.merge("origin" => "z" * 32),
      head.merge("expires" => 0), head.merge("expires" => 2**32), head.merge("data" => [])].each do |bad|
      assert_raises(Invalid) { Codec.validate!(bad) }
    end
    { "extra" => 1, "time" => -1, "mail" => 0, "name" => "", "comment" => "\xFF", "released" => true,
      "size" => 0, "parts" => 2, "binding" => "", "sha256" => "A" * 64 }.each do |key, value|
      assert_raises(Invalid) { Codec.validate!(change(head, key => value)) }
    end
    { "extra" => 1, "head" => "a", "index" => -1, "payload" => "A===" }.each do |key, value|
      assert_raises(Invalid) { Codec.validate!(change(part, key => value)) }
    end
    ["", "/x==", "/w==\n", "A" * (4 + Codec::PART_BYTES / 3 * 4)].each do |payload|
      assert_raises(Invalid) { Codec.validate!(change(part, "payload" => payload)) }
    end
  end

  def test_rejects_bad_inputs_before_emission
    [{ bytes: "" }, { bytes: "x" * (16 * 1024 * 1024 + 1) }, { binding: nil }, { binding: "\xff" },
      { binding: "{}".encode("UTF-16LE") }, { binding: "x" * (180 * 1024 + 1) }, { binding: "a\0b" },
      { expires: -1 }, { sender: 0 }].each do |options|
      assert_raises(Invalid) { stream(**options).each { flunk "Invalid file emitted" } }
    end
    [ { "file" => "0" * 64 }, { "type" => "draft_file" }, { "name" => "Private\0text" },
      { "comment" => "x" * 65_536 }, { "released" => nil } ].each do |fields|
      error = assert_raises(Invalid) { stream(@file.merge(fields)).to_a }
      refute_includes error.message, "Private résumé"
    end
    binding = JSON.generate("x" * (180 * 1024 - 2))
    assert_equal binding, stream(binding: binding).first.dig("data", "binding")
    # Individually legal strings can exceed the history bound after JSON escaping.
    assert_raises(Invalid) do
      stream(@file.merge("comment" => "\u0001" * 65_535), binding: JSON.generate("\\" * 90_000)).first
    end
  end

  def test_missing_repeated_reordered_or_wrong_parts
    head, first, last = stream(bytes: "x" * (Codec::PART_BYTES + 1)).to_a
    [ [first], [head], [head, first], [head, last, first], [head, first, first, last],
      [head, first, head, last], [head, first, change(last, "payload" => "eXk=")],
      [head, first, change(last, "payload" => "eQ==")] ].each do |bad|
      assert_raises(Invalid) { Codec.each_file(bad) { flunk "Unverified bytes returned" } }
    end
    complete = [head, first, last]
    assert_raises(Invalid) { Codec.each_file(complete * 2).to_a }
    assert_raises(Invalid) { Codec.each_file(complete + [last]).to_a }
  end

  def test_identical_payloads_cannot_cross_files_letters_or_owners
    head, part = stream.to_a
    [ { origin: "d" * 32 }, { sender: 4 }, { engine: "mybb18" }, { expires: 402 },
      { binding: "{}" } ].each do |options|
      different = stream(**options).to_a.last
      assert_raises(Invalid) { Codec.each_file([head, different]).to_a }
    end
    [ { "id" => 2 }, { "mail" => 42 }, { "name" => "Different" } ].each do |changes|
      other = stream(@file.merge(changes)).first
      assert_raises(Invalid) { Codec.each_file([other, part]).to_a }
    end
    assert_raises(Invalid) { Codec.each_file([head, part.merge("expires" => 402)]).to_a }
    assert_raises(Invalid) { Codec.each_file([head.merge("expires" => 402), part.merge("expires" => 402)]).to_a }
  end

  def test_store_verification_requires_contiguous_complete_records
    head, part = stream.to_a
    unrelated = { "kind" => "revision" }
    verifier = Codec::Verifier.new
    [unrelated, head, part, unrelated].each { |row| assert_nil verifier.accept(row) }
    assert verifier.finish!
    [ [head], [part], [head, unrelated, part], [head, part, head, part],
      [head, change(part, "payload" => "AA==")] ].each do |rows|
      check = Codec::Verifier.new
      assert_raises(Invalid) do
        rows.each { |row| check.accept(row) }
        check.finish!
      end
    end
  end
end
