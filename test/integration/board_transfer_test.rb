require "test_helper"

class BoardTransferTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @writer = create_member(name: "Writer")
    @forum = Category.create!(name: "Club").forums.create!(name: "Trip")
    @topic = @forum.start_topic(@writer, "Café", "Hello @Host")
    @topic.posts.create!(member: @writer, body: "next\nline")
    @topic.update!(locked: true, pinned: true, view_count: 512_441)
    @hidden = @forum.start_topic(@writer, "Hidden", "deleted")
    @hidden.posts.first.update_column(:removed_at, Time.current)
    @restricted = @forum.category.forums.create!(name: "Private", access_mode: "staff")
    @restricted.start_topic(@writer, "Restricted", "private words")
    @root = Pathname.new(Dir.mktmpdir).realpath
    @path = @root.join("test.jsonl")
    BoardTransfer::Export.run(@path)
    @params = { source: "camera", current_password: "correct horse battery staple" }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "owners rehearse, confirm and inspect access without generating notifications" do
    get admin_transfer_path
    assert_redirected_to new_session_path
    sign_in(@writer)
    get admin_transfer_path
    assert_response :forbidden
    post download_admin_transfer_path
    assert_response :forbidden
    post admin_transfer_path, params: upload
    assert_response :forbidden
    delete session_path
    sign_in(@owner)
    get admin_transfer_path
    assert_response :ok
    assert_select "#export .move-counts", "Forums 1 · Topics 1 · Posts 2"
    post download_admin_transfer_path
    assert_response :success
    assert_equal @path.binread, response.body.b
    refute_match(/deleted|private words|password|Writer@/, response.body)
    before = [Forum.count, Post.count, Alert.count, Member.count]
    post admin_transfer_path, params: upload
    assert_response :ok
    assert_select "input[value='Import into private forums']"
    assert_select ".transfer-preview tbody th", "Trip"
    assert_select "#discussion-import .move-counts", /Forums held for owners 1 · Disabled author records 1/
    assert_equal %w[1 2], css_select(".transfer-preview tbody td").map(&:text)
    assert_select "small[data-reselect]"
    assert_not_includes response.body, "Hello @Host"
    assert_equal before, [Forum.count, Post.count, Alert.count, Member.count]
    assert_no_difference "Alert.count" do
      post admin_transfer_path, params: upload.merge(confirm: "yes")
    end
    assert_redirected_to admin_transfer_path
    follow_redirect!
    assert_select "a", text: "Access"
    imported = Forum.last
    assert_equal "staff", imported.access_mode
    topic = imported.topics.sole
    assert topic.locked? && topic.pinned?
    assert_equal 512_441, topic.view_count
    assert_equal @topic.posts.pluck(:body), topic.posts.pluck(:body)
    refute_equal @writer.id, topic.posts.first.member_id
    refute topic.posts.first.member.login_allowed?
    refute Member.directory.exists?(topic.posts.first.member_id)
    get topic_path(topic)
    assert_select ".post-author", text: /Writer \(archived\)/
    get "/imported/camera/topic/#{@topic.id}"
    assert_redirected_to topic_path(topic)
    delete session_path
    get "/imported/camera/post/#{@topic.posts.first.id}"
    assert_response :not_found
    imported.update!(access_mode: "public")
    get "/imported/camera/post/#{@topic.posts.first.id}"
    assert_redirected_to post_path(topic.posts.first)
    get "/imported/camera/forum/#{@forum.id}"
    assert_redirected_to forum_path(imported)
    assert PostSearch.new(nil, { q: "hello" }).posts.exists?(topic.posts.first.id)
    assert_raises(BoardTransfer::Invalid) { import.run }
  end

  test "requires a valid review bound to the exact file and password" do
    sign_in(@owner)
    assert_no_difference ["Post.count", "Member.count", "ImportReference.count"] do
      post admin_transfer_path, params: upload.merge(confirm: "yes")
      assert_response :unprocessable_content
      post admin_transfer_path, params: upload
      post admin_transfer_path, params: upload.merge(confirm: "yes", current_password: "wrong")
      assert_response :unprocessable_content
      post admin_transfer_path, params: upload
      @topic.update!(title: "Changed")
      @path = @root.join("different.jsonl")
      BoardTransfer::Export.run(@path)
      post admin_transfer_path, params: upload.merge(confirm: "yes")
      assert_response :unprocessable_content
      assert_includes response.body, "The file changed after the preview. Preview it again."
    end
  end

  test "malformed, incomplete and oversized imports roll back the entire package" do
    data = @path.read
    assert_no_difference ["Member.count", "Forum.count", "ImportReference.count", "Post.count"] do
      assert_raises(BoardTransfer::Invalid) { import.run(max_records: 2) }
      [data.lines[0...-1].join, data.sub("Hello", "Changed"), data + "{}\n",
       data.sub("Hello", "a" * 10_001), data.sub("Hello", "a" * 524_288), "null\n"].each do |bad|
        @path.write(bad)
        assert_raises(BoardTransfer::Invalid) { import.run }
      end
      assert_raises(BoardTransfer::Invalid) { BoardTransfer::Export.run(@root.join("no.jsonl"), ids: [@restricted.id]) }
      assert_raises(Errno::EEXIST) { BoardTransfer::Export.run(@path) }
    end
  end

  test "an inline preview keeps the native file chooser and independent password step" do
    @owner.update!(locale: "es-ES")
    sign_in(@owner)
    get admin_transfer_path
    assert_select "h1", "Importar y exportar"
    assert_select "form[data-preview=true] input[type=file]"
    assert_no_difference "ImportReference.count" do
      post admin_transfer_path, params: upload.except(:current_password), xhr: true, headers: { "Accept" => "text/html" }
      assert_response :ok
      assert_select "nav, .acp-menu", count: 0
      assert_select "#discussion-import h2", "Revisar la importación"
      assert_select "form[data-preview=false] input[type=password]"
      assert_select "input[type=hidden][name=confirm][value=yes]"
      assert_select "#discussion-import form[action=?][enctype=?]", admin_transfer_path, "multipart/form-data"
      assert_not_includes response.body, @params.fetch(:current_password)
      post admin_transfer_path(current_password: @params.fetch(:current_password)),
        params: upload.except(:current_password).merge(confirm: "yes")
      assert_response :unprocessable_content
      assert_select ".alert", /contraseña/
      post admin_transfer_path, params: upload.merge(confirm: "yes")
      assert_response :unprocessable_content
    end
  end

  test "a short list still shows the totals for all discussions" do
    13.times { |i| @forum.category.forums.create!(name: "Club #{i}") }
    @path = @root.join("many.jsonl")
    BoardTransfer::Export.run(@path)
    sign_in(@owner)
    post admin_transfer_path, params: upload
    assert_response :ok
    assert_select ".transfer-preview tbody tr", count: DiscussionPreview::MAX_FORUMS
    assert_select ".transfer-preview tfoot th", "All forums (14)"
    assert_equal %w[1 2], css_select(".transfer-preview tfoot td").map(&:text)
    assert_match(/first 12 forums/, response.body)
  end

  test "an owner at the shared transfer limit gets a way back without losing the source" do
    sign_in(@owner)
    8.times do
      post download_admin_transfer_path
      assert_response :ok
    end
    post admin_transfer_path, params: upload, xhr: true, headers: { "Accept" => "text/html" }
    assert_response :too_many_requests
    assert_equal "600", response.headers["Retry-After"]
    assert_select "#discussion-import [role=alert]", /ten minutes/
    assert_select "#source[value=camera]"
    post download_admin_transfer_path
    assert_response :too_many_requests
    assert_select ".acp-menu"
    assert_select ".alert", /transfer limit/
  end

  test "a released forum or activated author during import rolls back the entire batch" do
    trial = import
    trial.run
    changes = [
      -> { Forum.find(ImportReference.find_by!(source: "camera", kind: "forum").local_id).update!(access_mode: "public") },
      -> { Member.find(ImportReference.find_by!(source: "camera", kind: "author").local_id).update!(suspended_at: nil) }
    ]
    changes.each do |change|
      assert_no_difference %w[Member.count Forum.count Post.count ImportReference.count] do
        error = assert_raises(BoardTransfer::Invalid) do
          import.run(apply: trial.approval) { |row| change.call if row["type"] == "post" }
        end
        assert_match(/Imported access changed/, error.message)
      end
    end
  end

  private

  def import
    BoardTransfer::Import.new(@path, source: "camera")
  end

  def upload
    @params.merge(package: Rack::Test::UploadedFile.new(@path.to_s, "application/octet-stream"))
  end
end
