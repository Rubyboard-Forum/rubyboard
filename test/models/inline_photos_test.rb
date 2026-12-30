require "test_helper"

class InlinePhotosTest < ActiveSupport::TestCase
  setup do
    member = create_member
    forum = Category.create!(name: "Club").forums.create!(name: "Photos")
    topic = forum.start_topic(member, "Photographs", "First")
    @post = topic.posts.first
    @other = topic.posts.create!(member: member, body: "Second")
    @image = PostImage.create!(post: @post, member: member, alt_text: "Own", jpeg: "fixture")
    @foreign = PostImage.create!(post: @other, member: member, alt_text: "Other", jpeg: "fixture")
    [["post", 100, @post.id], ["post", 101, @other.id],
     ["image", 901, @image.id], ["image", 902, @foreign.id]].each do |kind, old, local|
      ImportReference.create!(source: "old-board", kind: kind, original_id: old, local_id: local)
    end
  end

  test "remap only eligible markers scoped to the imported post" do
    @post.update!(markup: "markdown", body: <<~TEXT)
      Café
      {{photo:901}}
      {{photo:902}}
      {{photo:#{@image.id}}}
      > {{photo:901}}
      ```
      {{photo:901}}
      ```
    TEXT
    BoardMove::InlinePhotos.remap!("old-board")
    assert_equal <<~TEXT, @post.reload.body
      Café
      {{photo:#{@image.id}}}
      {{photo-unavailable:902}}
      {{photo-unavailable:#{@image.id}}}
      > {{photo:901}}
      ```
      {{photo:901}}
      ```
    TEXT
    assert_equal "Second", @other.reload.body
  end

  test "plain and BBCode placements are detected using their own quote and code rules" do
    @post.update!(markup: "bbcode", body: "[quote]\n{{photo:901}}\n[/quote]\n{{photo:901}}")
    @other.update!(markup: "plain", body: "> {{photo:902}}\n{{photo:902}}")
    BoardMove::InlinePhotos.remap!("old-board")
    assert_equal "[quote]\n{{photo:901}}\n[/quote]\n{{photo:#{@image.id}}}", @post.reload.body
    assert_equal "> {{photo:902}}\n{{photo:#{@foreign.id}}}", @other.reload.body
  end

  test "an external source marker stays unavailable even if a mapped image has that id" do
    @post.update!(body: "{{photo:901}}")
    BoardMove::InlinePhotos.remap!("old-board", trusted: false)
    assert_equal "{{photo-unavailable:901}}", @post.reload.body
  end
end
