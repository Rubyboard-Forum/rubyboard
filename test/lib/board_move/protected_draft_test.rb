require "minitest/autorun"
require_relative "../../../lib/board_transfer"
require_relative "../../../lib/board_move"
require_relative "../../../lib/board_move/history_cipher"
require_relative "../../../lib/board_move/history_record"
require_relative "../../../lib/board_move/protected_draft"

class ProtectedDraftTest < Minitest::Test
  Codec = BoardMove::ProtectedDraft
  History = BoardMove::HistoryRecord
  Invalid = BoardMove::Invalid

  def setup
    @options = { engine: "smf20", origin: "c" * 32, signature: "a" * 64, member: 12, expires: 2000 }
    @draft = { "type" => "draft", "id" => 51, "member" => 12, "forum" => 7, "topic" => 0,
      "time" => 1000, "subject" => "Club notes éditeur 東京", "body" => "Quoted \"text\"\nBody", "markup" => "bbcode",
      "question" => "Choose?", "options" => "A\nB", "days" => "4", "expires_at" => 2000 }
    @mail = { "type" => "mail_draft", "id" => 51, "member" => 12, "time" => 1100, "subject" => "Private notes",
      "body" => "Email draft\r\n", "to" => [91], "bcc" => [99], "reply" => 8, "reply_type" => "message", "imported_until" => 2000 }
    @bytes = "\xff\0data".b
    @file = { "type" => "draft_file", "id" => 51, "draft" => 99, "time" => 1500, "name" => "Private résumé 東京.txt",
      "released" => true, "file" => Digest::SHA256.hexdigest(@bytes) }
  end

  def stream(row = @draft, **options)
    Codec.each_record(row: row, **@options.merge(options))
  end

  def decode(rows, **options)
    out = []
    decoder = Codec::Decoder.new(**options) { |head, row, bytes| out << [head, row, bytes] }
    rows.each { |record| assert_nil decoder.accept(record) }
    assert decoder.finish!
    out
  end

  def verify(rows, **options)
    verifier = Codec::Verifier.new(**options)
    rows.each { |row| assert_nil verifier.accept(row) }
    assert verifier.finish!
  end

  def change(row, data)
    row.merge("data" => row.fetch("data").merge(data))
  end

  def test_native_only_and_exact_mapped_draft_metadata_including_reply
    records = stream.to_a + stream(@mail, reply_signature: "b" * 64).to_a + stream(@file, bytes: @bytes).to_a
    assert_equal %w[draft_original_head mail_draft_head draft_upload_head], Codec::HEADS
    assert_equal %w[draft_original_part mail_draft_part draft_upload_part], Codec::PARTS
    assert_empty History::KINDS & Codec::KINDS
    assert_empty Codec::KINDS - History::NATIVE_ONLY
    assert_empty Codec::KINDS - History::ALL_KINDS
    records.each do |row|
      assert_same row, Codec.validate!(row)
      assert_same row, History.validate!(row)
      assert_equal({ "member" => 12 }, row["original"])
      assert_equal ["smf20", "c" * 32, 12, 51, 2000], row.values_at("engine", "origin", "member", "id", "expires")
      assert_equal false, History.expired?(row, 1999)
      assert_equal true, History.expired?(row, 2000)
    end
    rows = decode(records, engine: "smf20")
    assert_equal [@draft, @mail, @file.slice(*Codec::FILE_FIELDS)], rows.map { |_, row, _| row }
    assert_equal [nil, nil, @bytes], rows.map(&:last)
    assert_equal "b" * 64, rows[1].first.dig("data", "reply_signature")
    assert_equal [1000, 1100, 1500], rows.map { |head, _, _| head["time"] }
    assert_equal ["a" * 64] * 3, rows.map { |head, _, _| head.dig("data", "signature") }
    verify(records)
    single_native_reply = @mail.reject { |key, _| key == "reply_type" }
    decoded = decode(stream(single_native_reply, reply_signature: "b" * 64)).fetch(0)
    assert_equal single_native_reply, decoded[1]
    assert_equal "b" * 64, decoded[0].dig("data", "reply_signature")
  end

  def test_phpbb_addresses_require_a_verified_row_and_cannot_hold_an_extra_copy_of_the_writing
    fields = @mail.except("subject", "body", "reply_type").merge("native_draft_digest" => "d" * 64)
    options = { engine: "phpbb33", reply_signature: "e" * 64 }
    rows = stream(fields, **options).to_a
    assert_equal fields, decode(rows, engine: "phpbb33").fetch(0).fetch(1)
    assert_raises(Invalid) { stream(fields, engine: "phpbb33").to_a }
    assert_raises(Invalid) { stream(fields, reply_signature: "e" * 64).to_a }
    [fields.merge("body" => "Secret"), fields.merge("subject" => "Subject"),
      fields.merge("native_draft_digest" => "invalid"), fields.merge("to" => [99]),
      fields.merge("reply_type" => "message"), fields.except("imported_until")].each do |bad|
      assert_raises(Invalid) { stream(bad, **options).to_a }
    end
    refute_includes JSON.generate(fields), "Private notes"
    assert_raises(Invalid) { BoardMove::MailDraft.validate!(fields) }
  end

  def test_largest_escaped_draft_and_upload_stay_below_envelope_limit
    draft = @draft.merge("body" => "\x01" * 500_000, "subject" => "\x02" * 4096)
    upload_bytes = (0..255).to_a.pack("C*") * (Codec::MAX_BYTES / 256)
    upload = @file.merge("file" => Digest::SHA256.hexdigest(upload_bytes))
    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    verifier = Codec::Verifier.new(engine: "smf20")
    count = 0
    completed = 0
    decoder = Codec::Decoder.new(engine: "smf20") do |head, row, bytes|
      completed += 1
      if completed == 1
        assert_equal draft, row
        assert_nil bytes
        assert_operator head.dig("data", "size"), :>, 640 * 1024
      else
        assert_equal upload.slice(*Codec::FILE_FIELDS), row
        assert_equal upload_bytes, bytes
        assert_equal Encoding::BINARY, bytes.encoding
      end
    end
    feed = ->(record) do
      count += 1
      assert_operator JSON.generate(record).bytesize, :<=, 600 * 1024
      token = cipher.seal(record, ["fixture", count])
      refute_includes token, "Private résumé"
      recovered = cipher.open(token, ["fixture", count])
      assert_nil verifier.accept(recovered)
      assert_nil decoder.accept(recovered)
    end
    stream(draft).each(&feed)
    assert_equal 1, completed
    stream(upload, bytes: upload_bytes).each(&feed)
    assert_equal 2, completed
    assert count > Codec::MAX_PARTS + 2
    assert verifier.finish!
    assert decoder.finish!
  end

  def test_expiry_and_exact_owner_checks_before_emission
    invalid_inputs = [
      [@draft, { member: 13 }], [@draft, { member: 0 }], [@draft, { expires: nil }],
      [@draft, { expires: 1999 }], [@draft, { expires: 1000 }], [@draft, { expires: 2000.0 }],
      [@mail, { expires: nil }], [@mail, { expires: 2**32 }], [@mail, { expires: 2100 }],
      [@mail, { reply_signature: "B" * 64 }], [@mail.reject { |key, _| %w[reply reply_type].include?(key) }, { reply_signature: "b" * 64 }],
      [@draft, { reply_signature: "b" * 64 }], [@file, { bytes: @bytes, expires: 1499 }],
      [@file, { bytes: @bytes, expires: 1500 }], [@file, { bytes: nil }], [@file, { bytes: "" }],
      [@file, { bytes: "wrong" }], [@draft, { bytes: "unexpected" }], [@draft, { engine: "rubyboard" }],
      [@draft, { signature: "x" * 64 }], [@draft, { origin: "c" * 31 }], [@draft.merge("topic" => -1), {}],
      [@draft.merge("body" => "x" * 500_001), {}], [@draft.merge("body" => "\0"), {}],
      [@draft.merge("body" => "\xff"), {}], [@mail.merge("to" => [99]), {}],
      [@mail.merge("bcc" => [0]), {}], [@file.merge("released" => nil), { bytes: @bytes }],
      [@file.merge("name" => " "), { bytes: @bytes }], [@file.merge("draft" => 0), { bytes: @bytes }]
    ]
    invalid_inputs.each do |row, options|
      error = assert_raises(Invalid) { stream(row, **options).each { flunk "Invalid input emitted" } }
      refute_includes error.message, "Private résumé"
      refute_includes error.message, "Club notes"
    end
    draft = @draft.reject { |key, _| key == "expires_at" }
    head, row, = decode(stream(draft, expires: nil)).fetch(0)
    refute head.key?("expires")
    assert_equal draft, row
    mail = @mail.reject { |key, _| key == "imported_until" }
    head, row, = decode(stream(mail)).fetch(0)
    assert_equal 2000, head["expires"]
    assert_equal mail, row
    head, row, bytes = decode(stream(@file, bytes: @bytes, expires: nil)).fetch(0)
    refute head.key?("expires")
    assert_equal @file.slice(*Codec::FILE_FIELDS), row
    assert_equal @bytes, bytes
  end

  def test_strict_metadata_and_part_shape
    head, part = stream(@file, bytes: @bytes).to_a
    [nil, [], {}, head.merge("member" => 0), head.merge("member" => 13), head.merge("id" => 51.0),
      head.merge("time" => 1500.0), head.merge("expires" => nil), head.merge("original" => { "member" => 12.0 }),
      head.merge("original" => { "member" => 12, "actor" => 2 }), head.merge("forum" => 7), head.merge("engine" => "rubyboard"),
      head.merge("table" => "draft_original"), head.merge("kind" => "draft_original_head"), head.merge("data" => [])].each do |bad|
      assert_raises(Invalid) { Codec.validate!(bad) }
    end
    { "extra" => 1, "name" => "", "released" => "yes", "size" => 0, "parts" => 2,
      "draft" => 0, "signature" => "x" * 64, "sha256" => "a" * 63, "reply_signature" => "b" * 64 }.each do |key, value|
      assert_raises(Invalid) { Codec.validate!(change(head, key => value)) }
    end
    { "extra" => 1, "head" => "a", "index" => -1, "payload" => "A===" }.each do |key, value|
      assert_raises(Invalid) { Codec.validate!(change(part, key => value)) }
    end
    ["", "/x==", "/w==\n", "A" * (4 + Codec::PART_BYTES / 3 * 4)].each do |payload|
      assert_raises(Invalid) { Codec.validate!(change(part, "payload" => payload)) }
    end
    reordered = head.merge("data" => head.fetch("data").to_a.reverse.to_h)
    assert_equal [reordered, @file.slice(*Codec::FILE_FIELDS), @bytes], decode([reordered, part]).fetch(0)
  end

  def test_repeated_or_mixed_parts_fail_and_distinct_origins_and_types_work
    bytes = "x" * (Codec::PART_BYTES + 1)
    file = @file.merge("file" => Digest::SHA256.hexdigest(bytes))
    head, first, last = stream(file, bytes: bytes).to_a
    unrelated = { "kind" => "revision" }
    [[first], [head], [head, first], [head, last, first], [head, first, first, last],
      [head, first, head, last], [head, first, change(last, "payload" => "eXk=")],
      [head, first, change(last, "payload" => "eQ==")], [head, unrelated, first, last]].each do |bad|
      assert_raises(Invalid) { verify(bad) }
      decoder = Codec::Decoder.new { flunk "Unverified bytes returned" }
      assert_raises(Invalid) do
        bad.each { |row| decoder.accept(row) }
        decoder.finish!
      end
    end
    valid = [head, first, last]
    assert_raises(Invalid) { verify(valid * 2) }
    assert_raises(Invalid) { verify(valid + [last]) }
    assert_raises(Invalid) { verify(valid, engine: "smf21") }
    moved = stream(file, bytes: bytes, origin: "d" * 32).to_a
    assert_raises(Invalid) { verify([head, first, moved.last]) }
    verify([unrelated] + valid + moved + stream(@draft).to_a + [unrelated] + stream(@mail).to_a)
    [ { signature: "b" * 64 }, { member: 13 }, { origin: "d" * 32 }, { expires: 2100 }, { engine: "smf21" } ].each do |options|
      wrong = stream(file, bytes: bytes, **options).to_a.last
      assert_raises(Invalid) { verify([head, first, wrong]) }
    end
    different_file = file.merge("name" => "other")
    assert_raises(Invalid) { verify([head, first, stream(different_file, bytes: bytes).to_a.last]) }
  end

  def test_digest_alone_cannot_validate_a_forged_draft_body
    head, = stream.to_a
    payloads = ["{", "[]", "{}", "\xff".b, JSON.generate(@draft.merge("member" => 13)),
      JSON.generate(@draft.merge("id" => 52)), JSON.generate(@draft.merge("time" => 1100)),
      JSON.generate(@draft.merge("type" => "mail_draft")), JSON.generate(@draft.merge("expires_at" => 1999)),
      JSON.generate(@draft.merge("body" => "\0")), JSON.generate(@draft).sub('"id":51', '"id":51,"id":51')]
    payloads.each do |payload|
      forged_head = change(head, "size" => payload.bytesize, "parts" => 1, "sha256" => Digest::SHA256.hexdigest(payload))
      identity = Digest::SHA256.hexdigest(JSON.generate([forged_head.values_at(*Codec::SUBJECT), forged_head.fetch("data").sort]))
      part = forged_head.merge("kind" => "draft_original_part", "data" => { "head" => identity, "index" => 0,
        "payload" => Base64.strict_encode64(payload) })
      assert_raises(Invalid) { verify([forged_head, part]) }
      decoder = Codec::Decoder.new { flunk "Invalid draft returned" }
      assert_raises(Invalid) do
        decoder.accept(forged_head)
        decoder.accept(part)
      end
    end
    mail = @mail.reject { |key, _| %w[reply reply_type].include?(key) }
    head, part = stream(mail).to_a
    forged_head = change(head, "reply_signature" => "b" * 64)
    identity = Digest::SHA256.hexdigest(JSON.generate([forged_head.values_at(*Codec::SUBJECT), forged_head.fetch("data").sort]))
    assert_raises(Invalid) { verify([forged_head, change(part, "head" => identity)]) }
  end
end
