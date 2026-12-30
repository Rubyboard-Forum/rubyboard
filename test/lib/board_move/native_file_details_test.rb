require "minitest/autorun"
require_relative "../../../lib/board_transfer"
require_relative "../../../lib/board_move"
require_relative "../../../lib/board_move/history_record"

class NativeFileDetailsTest < Minitest::Test
  Details = BoardMove::NativeFileDetails
  Invalid = BoardMove::Invalid
  History = Struct.new(:row) do
    def save_file_details(id, post, data)
      self.row = BoardMove::HistoryRecord.build({ "table" => "attachments", "kind" => Details::KIND,
        "id" => id, "post" => post, "time" => 0, "data" => data }, engine: "smf21", origin: "f" * 32)
    end

    def file_details(sequence)
      raise "Unexpected sequence" unless sequence == 4
      row
    end
  end

  def setup
    @choice = ENV["PRESERVE_POST_FILES"]
    ENV["PRESERVE_POST_FILES"] = "yes"
    @warnings = []
    @history = History.new
    @original = { "filename" => "Earlier café.png", "uploaded" => 0, "comment" => "Original private caption" }
    @row = { "type" => "image", "id" => 33, "source_file" => @original }
    @current = { "filename" => "Display.jpg" }
    @attrs = { id: 8, post: 9, source_file: @current, alt: "Live caption" }
    @bytes = "rendered".b
    @writer = adapter(:write)
    @reader = adapter(:read)
    save
  end

  def teardown
    ENV["PRESERVE_POST_FILES"] = @choice
  end

  def test_exact_slot_recovers_private_values_without_changing_live_fields
    @reader.register(@history.row, 4)
    @reader.recover(@history, "image", @bytes, @attrs)
    @reader.finish
    assert_equal @original, @attrs.fetch(:source_file)
    assert_equal "Live caption", @attrs.fetch(:alt)
    assert_empty @warnings
    assert_includes BoardMove::HistoryRecord::NATIVE_ONLY, Details::KIND
  end

  def test_no_recovery_after_changed_bytes_kind_post_or_unverifiable_binding
    [["image", "different", 9], ["attachment", @bytes, 9], ["image", @bytes, 10]].each do |kind, bytes, post|
      @reader.register(@history.row, 4)
      current = @attrs.merge(post: post)
      @reader.recover(@history, kind, bytes, current)
      assert_equal @current, current.fetch(:source_file)
    end
    @history.row["data"]["binding"] = "0" * 64
    @reader.register(@history.row, 4)
    @reader.recover(@history, "image", @bytes, @attrs)
    assert_equal @current, @attrs.fetch(:source_file)
    assert_equal 4, @warnings.size
    refute_includes @warnings.to_s, "Original private caption"
  end

  def test_duplicated_and_absent_slots_stay_unresolved
    2.times { @reader.register(@history.row, 4) }
    @reader.recover(@history, "image", @bytes, @attrs)
    @reader.register(@history.row, 4)
    @reader.finish
    assert_equal @current, @attrs.fetch(:source_file)
    assert_equal 2, @warnings.size
    assert_raises(Invalid) { @reader.register(@history.row.merge("engine" => "smf20"), 4) }
  end

  def test_opt_out_omits_original_time_and_private_values_even_with_a_prepared_table
    ENV["PRESERVE_POST_FILES"] = "no"
    off = adapter(:read)
    refute off.native_upload(@row).key?("source_file")
    off.register(@history.row, 4)
    off.recover(@history, "image", @bytes, @attrs)
    refute @attrs.key?(:source_file)
    @history.row = nil
    @writer = adapter(:write)
    save
    assert_nil @history.row
    assert_equal 2, @warnings.size
  end

  def test_history_rejects_mismatched_references_extra_fields_and_bad_encodings
    row = @history.row
    [{ "engine" => "rubyboard" }, { "post" => 45 }, { "expires" => 1 }, { "table" => "messages" }].each do |values|
      assert_raises(Invalid) { BoardMove::HistoryRecord.validate!(row.merge(values)) }
    end
    [{ "binding" => "unbound" }, { "media" => "avatar" }, { "extra" => 1 }, { "details" => "{" },
      { "details" => '{"uploaded":1,"uploaded":2}' }, { "details" => '{"unknown":123}' }].each do |values|
      assert_raises(Invalid) { BoardMove::HistoryRecord.validate!(row.merge("data" => row["data"].merge(values))) }
    end
  end

  private

  def adapter(mode)
    instance = Details.new(nil, "smf21", mode: mode, issue: ->(*args) { @warnings << args })
    # The disposable database tests exercise actual native fingerprints.
    if instance.enabled?
      identity = instance.instance_variable_get(:@identity)
      def identity.file_fingerprint(kind:, id:, post:)
        "b" * 64 if kind == "image" && id == 8 && post == 9
      end
    end
    instance
  end

  def save
    @writer.save(@history, @row, id: 8, post: 9, rendered: Digest::SHA256.hexdigest(@bytes))
  end
end
