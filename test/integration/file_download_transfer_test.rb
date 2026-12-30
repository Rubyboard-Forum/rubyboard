require "test_helper"

class FileDownloadTransferTest < ActiveSupport::TestCase
  test "legacy files default to zero and explicit totals must be portable integers" do
    assert_equal 0, BoardMove::FileDownloads.read({})
    assert_equal 2**63 - 1, BoardMove::FileDownloads.read("downloads" => 2**63 - 1)
    [nil, -1, 2**63, 3.14, "12", true, [], {}].each do |bad|
      assert_raises(BoardMove::Invalid) { BoardMove::FileDownloads.read("downloads" => bad) }
    end
  end

  test "recovery checks the original counter with every chunk and reads legacy headers" do
    bytes = "ab" * 250_000
    item = { "type" => "attachment", "id" => 81, "name" => "Old.txt", "post" => 13,
      "released" => false, "file" => Digest::SHA256.hexdigest(bytes) }
    options = { bytes: bytes, binding: "1" * 64, engine: "smf21", origin: "c" * 32, post: 9 }
    [{}, { "downloads" => 75 }].each do |extra|
      records = BoardMove::ProtectedPostFile.each_record(item.merge(extra), **options).to_a
      assert_operator records.length, :>, 2
      header, restored = BoardMove::ProtectedPostFile.each_file(records).to_a.sole
      assert_equal bytes, restored
      assert_equal extra, header.fetch("data").slice("downloads")
      header.fetch("data")["downloads"] = 33
      assert_raises(BoardMove::Invalid) { BoardMove::ProtectedPostFile.each_file(records).to_a }
    end
  end
end
