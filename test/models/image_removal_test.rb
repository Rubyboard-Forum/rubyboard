require "test_helper"

class ImageRemovalTest < ActiveSupport::TestCase
  setup do
    @member = create_member(avatar_version: SecureRandom.hex(12))
    @source = file_fixture("landscape.png").binread
    @photo = BoardImage.process!(StringIO.new(@source))
    @portrait = Avatar.create!(member: @member, jpeg_data: BoardImage.process!(StringIO.new(@source), avatar: true))
    forum = Category.create!(name: "Craft").forums.create!(name: "Workshop")
    post = forum.start_topic(@member, "A little cove", "The northern shore").posts.sole
    @image = PostImage.create!(post: post, member: @member, alt_text: "Cove", jpeg: @photo)
    @image_original = ImportedImageOriginal.store!(@image, @source)
    @avatar_original = ImportedImageOriginal.store!(@portrait, @source)
  end

  test "an empty or ambiguous choice never selects every original" do
    [nil, "", "image:*", "all ", "avatar:0", "post:7", "image:2.5", "image:0003", "image:#{2**63}"].each do |bad|
      assert_raises(BoardMove::Invalid) { BoardMove::ImageRemoval.new(bad) }
    end
  end

  test "a trial is scoped to the current file and never removes a published image" do
    photo = BoardMove::ImageRemoval.new("image:#{@image.id}")
    avatar = BoardMove::ImageRemoval.new("avatar:#{@member.id}")
    trial = photo.remove_from_board
    assert_equal [1, @source.bytesize], trial.values_at(:originals, :bytes)
    assert_equal [:originals, :bytes, :approval], trial.keys
    assert_equal 2, ImportedImageOriginal.count
    assert_raises(BoardMove::Invalid) { avatar.remove_from_board(apply: trial[:approval]) }
    assert_raises(BoardMove::Invalid) { BoardMove::ImageRemoval.new("all").remove_from_board(apply: trial[:approval]) }

    assert_difference "MediaBudget.used", -@source.bytesize do
      photo.remove_from_board(apply: trial[:approval])
    end
    assert_equal @photo, @image.reload.jpeg
    assert_equal @avatar_original, ImportedImageOriginal.sole
    assert_equal @source, @avatar_original.bytes_for(@portrait.reload)
    assert_raises(BoardMove::Invalid) { photo.remove_from_board(apply: trial[:approval]) }
    avatar.remove_from_board(apply: avatar.remove_from_board.fetch(:approval))
    assert_empty ImportedImageOriginal.all
    assert_equal [128, 128], BoardImage.jpeg_size(@portrait.reload.jpeg_data)
  end

  test "even a corrupt ciphertext can only be removed after a fresh review" do
    action = BoardMove::ImageRemoval.new("all")
    review = action.remove_from_board
    assert_equal [2, 2 * @source.bytesize], review.values_at(:originals, :bytes)
    ApplicationRecord.connection.execute("UPDATE imported_image_originals SET encoded_data='corrupt' WHERE id=#{@image_original.id}")
    assert_raises(BoardMove::Invalid) { action.remove_from_board(apply: review[:approval]) }
    assert_equal 2, ImportedImageOriginal.count
    fresh = action.remove_from_board
    assert_not_equal fresh[:approval], review[:approval]
    action.remove_from_board(apply: fresh[:approval])
    assert_empty ImportedImageOriginal.all
    assert_equal @photo, @image.reload.jpeg
    assert_equal @member.id, @portrait.reload.member_id
  end
end
