require "minitest/autorun"
require_relative "../../../lib/board_transfer"
require_relative "../../../lib/board_move"
require_relative "../../../lib/board_move/history_cipher"
require_relative "../../../lib/board_move/history_record"
require_relative "../../../lib/board_move/hidden_file"

class HiddenFileTest < Minitest::Test
  Codec = BoardMove::HiddenFile
  History = BoardMove::HistoryRecord
  Invalid = BoardMove::Invalid

  def setup
    @parent = parent
    @options = { parent: @parent, id: 51, name: "Hidden résumé 東京.pdf", bytes: "\xff".b }
  end

  def parent(engine: "smf21", kind: "removed", id: 42, origin: "c" * 32, member: 12, expires: 401)
    table, data = case engine
    when /^smf/
      ["messages", { "id_msg" => id, "id_topic" => 71, "id_board" => 13, "id_member" => member,
        "poster_time" => 101, "id_previous_board" => 11, "body" => "Unpublished text" }]
    when "mybb18"
      ["posts", { "pid" => id, "tid" => 71, "fid" => 13, "uid" => member, "dateline" => 101, "message" => "Unpublished text" }]
    else
      ["posts", { "post_id" => id, "topic_id" => 71, "forum_id" => 13, "poster_id" => member,
        "post_time" => 101, "post_text" => "Unpublished text" }]
    end
    original = { "kind" => kind, "table" => table, "id" => id, "time" => 101, "data" => data,
      "post" => id, "topic" => 71, "forum" => 11 }
    original["member"] = member if member
    original["expires"] = expires if expires
    History.build(original, engine: engine, origin: origin)
  end

  def stream(**options)
    Codec.each_record(**@options.merge(options))
  end

  def validate_stream(rows)
    verifier = Codec::Verifier.new
    rows.each { |row| assert_nil verifier.accept(row) }
    assert verifier.finish!
  end

  def change(row, data)
    row.merge("data" => row.fetch("data").merge(data))
  end

  def test_maximum_sealed_file_has_unique_original_keys_and_exact_parent_retention
    assert_includes History::KINDS, Codec::HEAD
    assert_includes History::KINDS, Codec::PART
    refute_includes History::NATIVE_ONLY, Codec::HEAD
    refute_includes History::NATIVE_ONLY, Codec::PART
    bytes = (0..255).to_a.pack("C*") * (Codec::MAX_BYTES / 256)
    digest = Digest::SHA256.hexdigest(bytes)
    verifier = Codec::Verifier.new
    cipher = BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    assert_nil verifier.accept(cipher.open(cipher.seal(@parent, ["fixture", 0]), ["fixture", 0]))
    keys, count = [@parent.values_at("origin", "table", "id")], 0
    decoded_bytes = 0
    stream(bytes: bytes).each do |row|
      count += 1
      assert_operator JSON.generate(row).bytesize, :<=, 600 * 1024
      assert_equal @parent.values_at("engine", "origin", "time", "expires", "member"), row.values_at("engine", "origin", "time", "expires", "member")
      assert_equal({ "member" => 12 }, row.fetch("original"))
      refute row.key?("post")
      refute row.key?("forum")
      refute row.key?("topic")
      assert_equal 51, row.fetch("id")
      keys << row.values_at("origin", "table", "id")
      context = ["fixture", count]
      token = cipher.seal(row, context)
      refute_includes token, "Hidden résumé"
      decoded = cipher.open(token, context)
      assert_same decoded, Codec.validate!(decoded)
      assert_nil verifier.accept(decoded)
      data = decoded.fetch("data")
      if count == 1
        assert_equal "hidden_files", row.fetch("table")
        assert_equal ["removed", 42, "messages", "Hidden résumé 東京.pdf", bytes.bytesize, Codec::MAX_PARTS, digest],
          data.values_at("parent_kind", "parent_id", "parent_table", "name", "size", "parts", "sha256")
      else
        index = count - 2
        assert_equal "hidden_part_#{index}", row.fetch("table")
        assert_equal ["removed", index], data.values_at("parent_kind", "index")
        chunk = Base64.strict_decode64(data.fetch("payload"))
        assert_equal bytes.byteslice(index * Codec::PART_BYTES, Codec::PART_BYTES), chunk
        decoded_bytes += chunk.bytesize
      end
    end
    assert_equal Codec::MAX_PARTS + 1, count
    assert_equal Codec::MAX_BYTES, decoded_bytes
    assert_equal keys.size, keys.uniq.size
    assert verifier.finish!
  end

  def test_compact_reference_preserves_native_identity_and_no_post_body
    BoardMove::ENGINES.each do |engine|
      native = parent(engine: engine)
      assert Codec.parent?(native)
      reference = Codec.parent_reference(native)
      assert reference.frozen?
      case engine
      when /^smf/
        assert_equal({ "id_msg" => 42, "id_topic" => 71, "id_board" => 13, "id_member" => 12, "poster_time" => 101 }, reference.fetch("data"))
      when "mybb18"
        assert_equal({ "pid" => 42, "tid" => 71, "fid" => 13, "uid" => 12, "dateline" => 101 }, reference.fetch("data"))
      else
        assert_equal({ "post_id" => 42, "topic_id" => 71, "forum_id" => 13, "poster_id" => 12, "post_time" => 101 }, reference.fetch("data"))
      end
      refute_includes reference.inspect, "Unpublished text"
      full = stream(parent: native).to_a
      compact = stream(parent: reference).to_a
      assert_equal full, compact
      validate_stream([native, *compact])
    end
  end

  def test_multiple_parents_and_files_can_be_separated_by_ordinary_history
    other_parent = parent(engine: "phpbb33", kind: "pending", id: 43, origin: "d" * 32, member: nil, expires: nil)
    records = [@parent]
    70.times do |i|
      records << History.build({ "kind" => "moderation", "table" => "mod_log", "id" => i + 1, "time" => 100,
        "data" => { "reason" => "Private staff entry" } }, engine: "mybb18", origin: "e" * 32)
    end
    records << other_parent
    records.concat(stream(id: 51).to_a)
    records.concat(stream(parent: other_parent, id: 51).to_a)
    records.concat(stream(id: 52, bytes: "x" * Codec::PART_BYTES).to_a)
    anonymous_head = records.find { |row| row["kind"] == Codec::HEAD && row["origin"] == other_parent["origin"] }
    refute anonymous_head.key?("expires")
    refute anonymous_head.key?("member")
    assert_empty anonymous_head.fetch("original")
    validate_stream(records)
  end

  def test_binding_uses_immutable_parent_fields_but_survives_member_remapping_and_key_order
    rows = stream.to_a
    remap = ->(row) { History.remap(row) { |_, original| original + 100 } }
    changed_parent = remap.call(@parent)
    changed_parent["data"] = changed_parent.fetch("data").to_a.reverse.to_h
    changed_parent["original"] = changed_parent.fetch("original").to_a.reverse.to_h
    changed_rows = rows.map(&remap)
    assert_equal rows.first.dig("data", "binding"), Codec.parent_reference(changed_parent).fetch("binding")
    assert_equal changed_rows, stream(parent: changed_parent).to_a
    validate_stream([changed_parent, *changed_rows])
    assert_raises(Invalid) { validate_stream([changed_parent, *rows]) }

    unlinked = ->(row) { History.remap(row) { |_, _| nil } }
    unlinked_parent = unlinked.call(@parent)
    unlinked_rows = rows.map(&unlinked)
    refute unlinked_rows.first.key?("member")
    assert_equal({ "member" => 12 }, unlinked_rows.first.fetch("original"))
    assert_equal unlinked_rows, stream(parent: unlinked_parent).to_a
    validate_stream([unlinked_parent, *unlinked_rows])
  end

  def test_optional_source_file_metadata_is_sealed_with_parent_and_file_parts
    metadata = { "filename"=>"../Private original.pdf", "uploaded"=>0, "comment"=>"Earlier <private caption>" }
    rows = stream(source_file: metadata, downloads: 17, bytes: "x"*(Codec::PART_BYTES+1)).to_a
    assert_equal metadata, Codec.source_file(rows.first.fetch("data"))
    assert_equal 17, rows.first.dig("data","downloads")
    assert_equal @options[:name], rows.first.dig("data","name")
    validate_stream([@parent,*rows])
    legacy = stream(bytes: "x"*(Codec::PART_BYTES+1), downloads: 17).to_a
    assert_nil Codec.source_file(legacy.first.fetch("data"))
    validate_stream([@parent,*legacy])
    [legacy.first, change(rows.first,"source_file"=>JSON.generate(metadata.merge("uploaded"=>2)))].each do |wrong|
      assert_raises(Invalid) { validate_stream([@parent,wrong,*rows.drop(1)]) }
    end
    ["{}",'{"uploaded":1,"uploaded":2}',"[]",nil,{"filename"=>"invalid"},'{"comment":"\u0000"}'].each do |bad|
      assert_raises(Invalid) { Codec.validate!(change(rows.first,"source_file"=>bad)) }
    end
    cipher=BoardMove::HistoryCipher.new(SecureRandom.random_bytes(32))
    sealed=cipher.seal(rows.first,["source-file",1])
    refute_includes sealed, metadata["comment"]
    assert_equal metadata, Codec.source_file(cipher.open(sealed,["source-file",1]).fetch("data"))
  end

  def test_wrong_parent_kind_identity_before_order_or_expiry_never_verifies
    head, part = stream.to_a
    [
      @parent.merge("data" => @parent.fetch("data").merge("body" => "Different evidence")),
      @parent.merge("original" => @parent.fetch("original").merge("member" => 99)),
      @parent.merge("kind" => "pending"), @parent.merge("engine" => "smf20"),
      @parent.merge("expires" => 402), @parent.merge("time" => 102), @parent.merge("origin" => "d" * 32)
    ].each do |wrong|
      assert_raises(Invalid) { validate_stream([wrong, head, part]) }
    end
    [ [head, part], [head, @parent, part], [@parent, @parent, head, part], [@parent, head, part, head, part] ].each do |bad|
      assert_raises(Invalid) { validate_stream(bad) }
    end
    different_parent = parent(id: 43)
    assert_raises(Invalid) { validate_stream([@parent, different_parent, head, part, *stream(parent: different_parent).to_a]) }
  end

  def test_rejects_bad_parent_and_file_inputs_before_emission
    [ @parent.merge("kind" => "revision"), @parent.merge("engine" => "rubyboard"), @parent.merge("table" => "privmsgs"),
      @parent.merge("table" => "posts"), @parent.merge("original" => { "post" => 43, "member" => 12 }) ].each do |bad|
      refute Codec.parent?(bad)
      assert_raises(Invalid) { stream(parent: bad).each { flunk "Invalid hidden file emitted" } }
    end
    [{ id: 0 }, { id: 2**63 }, { id: 3.0 }, { name: "" }, { name: "Private\0name" },
      { name: "\xff" }, { name: "é" * 513 }, { bytes: "" }, { bytes: nil }, { bytes: "x" * (Codec::MAX_BYTES + 1) }].each do |options|
      error = assert_raises(Invalid) { stream(**options).each { flunk "Invalid hidden file emitted" } }
      refute_includes error.message, "Hidden résumé"
    end
    name = "é" * 512
    assert_equal name, stream(name: name).first.dig("data", "name")
  end

  def test_strict_row_references_and_fields
    head, part = stream.to_a
    assert_same head, History.validate!(head)
    assert_same part, History.validate!(part)
    [nil, [], {}, head.merge("post" => 42), head.merge("member" => nil), head.merge("original" => {}),
      head.merge("original" => { "member" => 12, "post" => 42 }), head.merge("table" => "attachments"),
      head.merge("expires" => 100), head.merge("time" => 101.0), head.merge("engine" => "rubyboard"),
      head.merge("origin" => "Z" * 32), head.merge("kind" => "attachment")].each do |bad|
      assert_raises(Invalid) { Codec.validate!(bad) }
    end
    { "extra" => 1, "parent_kind" => "revision", "parent_id" => 0, "parent_table" => "privmsgs", "binding" => "A" * 64,
      "name" => "", "size" => 0, "parts" => 2, "sha256" => "a" * 63 }.each do |key, value|
      assert_raises(Invalid) { Codec.validate!(change(head, key => value)) }
    end
    { "parent_kind" => "report", "head" => "a", "index" => -1, "payload" => "A===" }.each do |key, value|
      assert_raises(Invalid) { Codec.validate!(change(part, key => value)) }
    end
    assert_raises(Invalid) { Codec.validate!(part.merge("table" => "hidden_part_1")) }
    ["", "/x==", "/w==\n", "A" * (4 + Codec::PART_BYTES / 3 * 4)].each do |payload|
      assert_raises(Invalid) { Codec.validate!(change(part, "payload" => payload)) }
    end
  end

  def test_rejects_incomplete_interleaved_wrongly_bound_or_tampered_parts
    head, first, last = stream(bytes: "x" * (Codec::PART_BYTES + 1)).to_a
    [ [head], [first], [head, first], [head, last, first], [head, first, first, last],
      [head, first, @parent, last], [head, first, change(last, "payload" => "eXk=")],
      [head, first, change(last, "payload" => "eQ==")], [head, first, change(last, "parent_kind" => "pending")],
      [head, first, last.merge("expires" => 402)], [head, first, last.merge("member" => 13)] ].each do |bad|
      assert_raises(Invalid) { validate_stream([@parent, *bad]) }
    end
    validate_stream([@parent, head, first, last])
  end
end
