require "test_helper"

class DraftFileReviewTest < ActiveSupport::TestCase
  setup do
    @owner = create_member
    @forum = Forum.create!(category: Category.create!(name: "Club"), name: "Private forum")
    @topic = @forum.topics.create!(title: "A discussion")
    @draft = Draft.create!(member: @owner, destination: @topic, imported: true, expires_at: 4.hours.from_now,
      body: "Private unsent text", subject: "Unsent title", version: SecureRandom.hex(16), submission_key: SecureRandom.uuid)
    @bytes = "Draft notes\x00\xff".b
    @file = DraftFile.hold!(draft: @draft, name: "Private notes.txt", bytes: @bytes)
    MoveReceipt.create!(source: "club", engine: "mybb18", checksum: "1" * 64, table_counts: {}, packaged: { "draft_file" => 1 },
      renamed: 0, exceptions: 0)
    ImportReference.create!(source: "club", kind: "draft", original_id: 4, local_id: @draft.id)
    ImportReference.create!(source: "club", kind: "draft_file", original_id: 44, local_id: @file.id)
    @review = BoardMove::DraftFileReview.new("club")
  end

  test "checksum review only releases the selected original file with matching action" do
    assert_equal @bytes.bytesize, MediaBudget.used
    assert_equal [{ file_id: 44, bytes: @bytes.bytesize, sha256: Digest::SHA256.hexdigest(@bytes), released: false }], listing
    assert_raises(BoardMove::Invalid) { BoardMove::DraftFileReview.new("other") }
    assert_raises(BoardMove::Invalid) { @review.review(45, action: "release") }
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "inspect") }

    trial = @review.review(44, action: "release")
    assert_equal %i[action applied approval bytes file_id released sha256], trial.keys.sort
    assert_nil @file.reload.released_at
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release", apply: "9" * 64) }
    assert @review.review(44, action: "release", apply: trial[:approval])[:released]
    assert_equal @bytes, @file.reload.verified_bytes
    assert_equal true, listing.sole[:released]
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "hold", apply: trial[:approval]) }
    undo = @review.review(44, action: "hold")
    assert_not @review.review(44, action: "hold", apply: undo[:approval])[:released]
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release", apply: trial[:approval]) }
    assert_nil @file.reload.released_at
  end

  test "changing draft writer, destination, forum or expiry invalidates the review" do
    trial = @review.review(44, action: "release")
    @draft.update!(member: create_member(name: "other"))
    assert_stale(trial)

    trial = @review.review(44, action: "release")
    @draft.update!(destination: @forum)
    assert_stale(trial)

    @draft.update!(destination: @topic)
    trial = @review.review(44, action: "release")
    @topic.update!(forum: Forum.create!(category: @forum.category, name: "Another forum"))
    assert_stale(trial)

    trial = @review.review(44, action: "release")
    @draft.update!(expires_at: 3.hours.from_now)
    assert_stale(trial)
    travel 5.hours do
      assert_empty listing
      assert_raises(BoardMove::Invalid) { @review.review(44, action: "release") }
    end
  end

  test "an unavailable owner, destination or original reference cannot be reviewed" do
    @owner.update_columns(closed_at: Time.current)
    assert_unavailable
    @owner.update_columns(closed_at: nil)
    @draft.update_columns(imported: false)
    assert_unavailable
    @draft.update_columns(imported: true)
    @topic.destroy!
    assert_unavailable

    @draft.update!(destination: @forum)
    assert_equal [44], listing.pluck(:file_id)
    ImportReference.find_by!(source: "club", kind: "draft").update!(source: "other")
    assert_unavailable
    ImportReference.find_by!(source: "other", kind: "draft").update!(source: "club")
    @forum.destroy!
    assert_unavailable
  end

  test "active content, incorrect checksum, changed receipt and restored generations invalidate release" do
    trial = @review.review(44, action: "release")
    DraftFile.where(id: @file.id).update_all(review_generation: "restored-copy")
    assert_stale(trial)
    trial = @review.review(44, action: "release")
    MoveReceipt.find_by!(source: "club").update!(checksum: "2" * 64)
    assert_stale(trial)

    DraftFile.where(id: @file.id).update_all(name: "unsafe.html")
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release") }
    DraftFile.where(id: @file.id).update_all(name: "safe.txt", encoded_data: Base64.strict_encode64("MZhello"),
      byte_size: 7, sha256: Digest::SHA256.hexdigest("MZhello"))
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release") }
    DraftFile.where(id: @file.id).update_all(sha256: "wrong")
    assert_raises(DraftFile::Invalid) { @review.review(44, action: "release") }
    assert_nil @file.reload.released_at
  end

  private

  def listing
    [].tap { |items| @review.each { |item| items << item } }
  end

  def assert_stale(trial)
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release", apply: trial[:approval]) }
    assert_nil @file.reload.released_at
  end

  def assert_unavailable
    assert_empty listing
    assert_raises(BoardMove::Invalid) { @review.review(44, action: "release") }
  end
end
