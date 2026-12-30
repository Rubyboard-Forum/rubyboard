require "test_helper"

class MailFileReviewTest < ActiveSupport::TestCase
  setup do
    @sender = create_member
    @letter = ImportedMessage.create!(sender: @sender, sent_copy: true, expires_at: 4.hours.from_now, body: "A letter")
    @bytes = "Private\x00\xff".b
    @file = ImportedMailFile.hold!(message: @letter, name: "Notes.txt", bytes: @bytes, comment: "Keep private")
    MoveReceipt.create!(source: "club", engine: "phpbb33", checksum: "1" * 64, table_counts: {}, packaged: { "mail_file" => 1 },
      renamed: 0, exceptions: 0)
    ImportReference.create!(source: "club", kind: "mail_item", original_id: 4, local_id: @letter.id)
    ImportReference.create!(source: "club", kind: "mail_file", original_id: 44, local_id: @file.id)
    @review = BoardMove::MailFileReview.new("club")
  end

  test "one review per attachment and delivery set with no private names in results" do
    assert_equal @bytes.bytesize, MediaBudget.used
    assert_equal @bytes.bytesize, BoardUsage.new.attachments
    @file.reload
    %w[name comment encoded_data sha256].each do |field|
      assert_not_includes @file.read_attribute_before_type_cast(field), @file.public_send(field)
    end
    list = []
    @review.each { |item| list << item }
    assert_equal [{ file_id: 44, bytes: @bytes.bytesize, sha256: Digest::SHA256.hexdigest(@bytes), released: false }], list
    assert_raises(BoardMove::Invalid) { BoardMove::MailFileReview.new("other") }
    assert_raises(BoardMove::Invalid) { @review.review(45, action: "release") }
    trial = @review.review(44, action: "release")
    assert_equal 1, trial[:readers]
    assert_nil @file.reload.released_at
    @letter.recipients.create!(member: create_member(name: "Peer"), kept: true, blind: true, opened: false)
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release", apply: trial[:approval]) }
    trial = @review.review(44, action: "release")
    assert_equal 2, trial[:readers]
    assert_not_includes trial.to_json, "Notes"
    assert @review.review(44, action: "release", apply: trial[:approval])[:released]
    undo = @review.review(44, action: "hold")
    assert_not @review.review(44, action: "hold", apply: undo[:approval])[:released]
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release", apply: trial[:approval]) }
    assert_nil @file.reload.released_at
  end

  test "a restored copy cannot use an approval from the original board" do
    trial = @review.review(44, action: "release")
    ImportedMailFile.where(id: @file.id).update_all("review_generation = 'another-copy'")
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release", apply: trial[:approval]) }
    assert_nil @file.reload.released_at
  end

  test "blocked types, corruption, stale time windows, cleanup and invalid actions" do
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "inspect") }
    ImportedMailFile.where(id: @file.id).update_all(name: "unsafe.html")
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release") }
    ImportedMailFile.where(id: @file.id).update_all(name: "safe.txt", encoded_data: Base64.strict_encode64("MZhello"),
      byte_size: 7, sha256: Digest::SHA256.hexdigest("MZhello"))
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release") }
    ImportedMailFile.where(id: @file.id).update_all(sha256: "wrong")
    assert_raises(ImportedMailFile::Invalid) { @review.review(44, action: "release") }
    travel 5.hours do
      @review.each { flunk "expired file still listed" }
      assert_raises(BoardMove::Invalid) { @review.review(44, action: "release") }
      PrivateMessage.purge_expired!
      assert_empty ImportedMailFile.all
      assert_equal 0, MediaBudget.used
    end
  end
end
