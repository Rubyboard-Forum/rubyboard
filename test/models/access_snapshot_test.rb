require "minitest/autorun"
require_relative "../../lib/board_transfer"
require_relative "../../lib/board_move"
require_relative "../../lib/board_move/package"
require_relative "../../lib/board_move/access_snapshot"

class AccessSnapshotTest < Minitest::Test
  Snapshot = BoardMove::AccessSnapshot
  Invalid = BoardMove::Invalid
  APPROVAL = "0123456789abcdef" * 4

  def setup
    @group = { "type" => "access_group", "table" => "groups", "id" => 12, "name" => "Club", "data" => {} }
    @membership = { "type" => "access_member", "table" => "user_group", "group" => 12, "member" => 2,
      "active" => false, "data" => { "user_id" => 2, "group_id" => 12, "user_pending" => 1 } }
    @rule = { "type" => "access_rule", "table" => "forum_grants", "forum" => 3, "group" => 12, "data" => {} }
    @ban = { "type" => "access_ban", "table" => "bans", "active" => true, "member" => 2,
      "starts" => 0, "ends" => 10, "data" => { "reason" => "Private\n東京 ❄️", "extra" => [nil, false, 1, "é"] } }
    @rows = [@group, @membership, @rule, @rule, @ban]
  end

  def stream(rows = @rows, engine: "phpbb33", approval: APPROVAL)
    Snapshot.each_record(rows, engine: engine, approval: approval)
  end

  def verify(chunks)
    recovered = []
    parser = Snapshot::Verifier.new { |history, record| recovered << [history["id"], record] }
    chunks.each { |history| parser.accept(history) }
    parser.finish!
    recovered
  end

  def change(chunk, data)
    chunk.merge("data" => chunk.fetch("data").merge(data))
  end

  def line_of_size(bytes)
    blank = @rule.merge("data" => { "note" => "" })
    padding = bytes - JSON.generate(blank).bytesize - 1
    blank["data"]["note"] = "x" * padding
    blank
  end

  def test_archive_has_no_local_links_and_retains_duplicate_rows_in_order
    assert_empty stream([]).to_a
    first = stream.to_a
    assert_equal 1, first.size
    record = first.fetch(0)
    assert_same record, Snapshot.validate!(record)
    assert_equal ["access_snapshot", "access_snapshot", 1, 0, {}, "phpbb33"],
      record.values_at("kind", "table", "id", "time", "original", "engine")
    assert_empty record.slice(*BoardMove::HistoryRecord::LINKS, "expires")
    assert_match(/\A[0-9a-f]{32}\z/, record["origin"])
    assert_equal [5, 1, APPROVAL], record["data"].values_at("count", "parts", "approval")
    assert_equal @rows.map { |row| JSON.generate(row) + "\n" }.join.b,
      Base64.strict_decode64(record.dig("data", "payload"))
    second = stream(engine: "rubyboard").to_a
    refute_equal record["origin"], second.first["origin"]
    assert_equal @rows * 2, verify(first + [{ "kind" => "warning" }] + second).map(&:last)
    assert_raises(Invalid) { verify(first * 2) }
    assert_empty verify([{ "kind" => "report" }])
  end

  def test_split_unicode_and_largest_package_line_through_authenticated_history
    assert_equal BoardMove::Package::MAX_LINE, Snapshot::MAX_LINE
    head = @rule.merge("data" => { "note" => "💡" })
    start = JSON.generate(head).b.index("💡".b)
    head["data"]["note"] = "a" * (Snapshot::PART_BYTES - start - 1) + "💡"
    rows = [head, @membership, line_of_size(Snapshot::MAX_LINE), @ban]
    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    chunks = stream(rows, engine: "smf21").map.with_index(1) do |chunk, number|
      assert_equal number, chunk["id"]
      assert_operator JSON.generate(chunk).bytesize, :<=, 600 * 1024
      token = cipher.seal(chunk, ["history", number])
      refute_includes token, "Private"
      BoardMove::HistoryRecord.validate!(cipher.open(token, ["history", number]))
    end
    refute Base64.strict_decode64(chunks.first.dig("data", "payload")).force_encoding("UTF-8").valid_encoding?
    assert_equal 1, chunks.map { |row| row["origin"] }.uniq.size
    recovered = verify(chunks)
    assert_equal rows, recovered.map(&:last)
    assert_equal [2, 2, chunks.size, chunks.size], recovered.map(&:first)
    assert_nil Snapshot::Verifier.new.finish!
    assert_raises(Invalid) { stream([line_of_size(Snapshot::MAX_LINE + 1)]).to_a }
  end

  def test_uninterrupted_sequence_and_exact_final_part
    chunks = stream([line_of_size(Snapshot::PART_BYTES)] * 3, engine: "mybb18").to_a
    assert_equal 3, chunks.size
    assert_equal [1, 2, 3], verify(chunks).map(&:first)
    a, b, c = chunks
    [[a], [b], [a, c, b], [a, b, b, c], [a, { "kind" => "warning" }, b, c],
      [a, b.merge("engine" => "smf20"), c], [a, b.merge("origin" => "f" * 32), c],
      [a, change(b, "count" => 4), c], [a, change(b, "parts" => 4), c],
      [a, change(b, "approval" => "a" * 64), c], [a, change(b, "payload" => "Cg=="), c]].each do |bad|
      assert_raises(Invalid) { verify(bad) }
    end
    assert_raises(Invalid) { verify(chunks.map { |item| change(item, "count" => 2) }) }
    assert_raises(Invalid) { verify(chunks.map { |item| change(item, "count" => 4) }) }
  end

  def test_envelope_and_strict_base64
    row = stream.first
    [nil, {}, row.except("data"), row.merge("member" => 5), row.merge("original" => { "actor" => 4 }),
      row.merge("time" => 0.0), row.merge("id" => 0), row.merge("id" => 2), row.merge("engine" => "other"),
      row.merge("origin" => "x" * 32), row.merge("expires" => 10), row.merge("table" => "other"),
      row.merge("data" => []), change(row, "extra" => 1), change(row, "count" => 0),
      change(row, "parts" => 1.0), change(row, "parts" => 2**63), change(row, "count" => 2**64),
      change(row, "approval" => "F" * 64), change(row, "approval" => nil)].each do |bad|
      assert_raises(Invalid) { Snapshot.validate!(bad) }
    end
    [nil, "", "!!!!", "Cg==\n", "Cg", "Ch==", Base64.strict_encode64("A" * Snapshot::PART_BYTES + "\n")].each do |bad|
      assert_raises(Invalid) { Snapshot.validate!(change(row, "payload" => bad)) }
    end
  end

  def test_line_validation_and_private_errors
    row = stream([@rule]).first
    ["\n", "null\n", "[]\n", "PrivateRaw\n", "\xff\n".b, JSON.generate(@rule),
      JSON.generate(@rule.merge("type" => "member")) + "\n",
      JSON.generate(@membership.merge("active" => true)) + "\n",
      JSON.generate(@rule.merge("data" => { "deep" => [[[[1]]]] })) + "\n",
      '{"type":"access_rule","table":"a","table":"PrivateRaw","data":{}}' + "\n"].each do |raw|
      error = assert_raises(Invalid) { verify([change(row, "payload" => Base64.strict_encode64(raw))]) }
      refute_includes error.full_message, "PrivateRaw"
    end
    [nil, :bad, @membership.merge("active" => true), @ban.merge("member" => -1),
      @rule.merge("data" => { "field" => "\xff".b }), @rule.merge("data" => { "field" => Float::INFINITY }),
      @rule.merge("data" => { field: nil }), @rule.merge("data" => { "field" => [[[[1]]]] })].each do |bad|
      assert_raises(Invalid) { stream([@rule, bad]).each { flunk "Partially emitted invalid input" } }
    end
    assert_raises(Invalid) { stream(engine: "other").to_a }
    assert_raises(Invalid) { stream(approval: "a" * 63).to_a }
  end

  def test_oversized_reassembled_line_never_reaches_consumer
    chunks = stream([line_of_size(Snapshot::MAX_LINE), @rule]).to_a
    final = chunks.last
    raw = Base64.strict_decode64(final.dig("data", "payload")).sub("\n", " \n")
    chunks[-1] = change(final, "payload" => Base64.strict_encode64(raw))
    decoder = Snapshot::Verifier.new { flunk "Oversized record exposed" }
    assert_raises(Invalid) { chunks.each { |row| decoder.accept(row) } }
  end
end
