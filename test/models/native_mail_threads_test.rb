require "test_helper"
require_relative "../../lib/board_move/native_mail_threads"

class NativeMailThreadsTest < ActiveSupport::TestCase
  class Output
    attr_reader :links, :issues
    def initialize
      @links = []
      @issues = []
    end

    def add(kind, **row)
      raise unless kind == "mail_thread"
      links << row
    end

    def issue(*args) = issues << args
  end

  setup do
    @out = Output.new
    @reader = BoardMove::NativeMailThreads::Reader.new("smf21")
    @link = BoardMove::HistoryRecord.build({ "kind" => "mail_thread", "id" => 1, "table" => "mail_threads",
      "time" => 0, "expires" => 1.day.from_now.to_i, "data" => { "child" => "1" * 64, "root" => "2" * 64 } },
      engine: "smf21", origin: "3" * 32)
  end

  test "a matching native root and a protected link agree only once" do
    @reader.register(@link)
    observe(2, 1, "1" * 64)
    observe(1, 1, "2" * 64)
    export
    assert_equal [{ letter_type: "message", letter: 2, root_type: "message", root: 1 }], @out.links
    assert_empty @out.issues
  end

  test "ambiguous or missing evidence cannot reconnect letters by numeric ID" do
    @reader.register(@link)
    observe(1, 1, "2" * 64)
    observe(2, 2, "1" * 64)
    observe(3, 3, "1" * 64)
    export
    assert_empty @out.links
    assert_equal 1, @out.issues.size
  end

  test "a new native link in conflict with an archive is not silently overridden" do
    @reader.register(@link)
    observe(1, 1, "2" * 64)
    observe(2, 2)
    observe(3, 2, "1" * 64)
    export
    assert_empty @out.links
    assert_equal 1, @out.issues.size
  end

  test "expired links, missing parents and cycles" do
    @reader.register(@link.merge("expires" => 1))
    observe(1, 1, "2" * 64)
    observe(2, 2, "1" * 64)
    observe(3, 4)
    observe(4, 3)
    observe(5, 6)
    export
    assert_empty @out.links
    assert_equal [3, 4, 5], @out.issues.map { |issue| issue[1] }
  end

  test "foreign engine, stale date, extra metadata or reused proof is invalid" do
    assert_raises(BoardMove::Invalid) { @reader.register(@link.merge("engine" => "mybb18")) }
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(@link.except("expires")) }
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(@link.merge("data" => @link["data"].merge("extra" => 4))) }
    assert_raises(BoardMove::Invalid) { BoardMove::HistoryRecord.validate!(@link.merge("data" => @link["data"].merge("root" => "1" * 64))) }
  end

  private

  def observe(id, head, *proofs)
    @reader.observe({ "id" => id, "time" => id }, "message", head, proofs)
  end

  def export
    @reader.export(@out, issue: @out.method(:issue))
  end
end
