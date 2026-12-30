require "test_helper"
require "tmpdir"

class BoardExportsTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir("board-exports-")).realpath
    @owner = create_member(name: "Host", role: "owner")
    @author = create_member(name: "Writer")
    @outsider = create_member(name: "Quiet")
    @forum = Category.create!(name: "Club").forums.create!(name: "Public & <open>")
    @topic = @forum.start_topic(@author, "News <script>bad()</script>",
      "**Hello** [outside](https://example.test/) :) <script>bad()</script>", markup: "markdown")
    @post = @topic.posts.first
    @post.update!(subject: "Lakes & <boats>")
    @portrait = File.open(file_fixture("landscape.png"), "rb") { |f| BoardImage.process!(f) }
    @photo = image(@post, 'Water "green" <&>')
    @poll = Poll.create!(topic: @topic, member: @author, question: "Where?", options: %w[Lake River])
    @poll.votes.create!(member: @outsider, choice: 2)
    @private = Category.create!(name: "Private category").forums.create!(name: "Private group", access_mode: "groups")
    group = Group.create!(name: "Private club")
    group.memberships.create!(member: @outsider)
    @private.forum_grants.create!(group: group, audience: "group", can_view: true, can_read: true)
    private_child = @private.category.forums.create!(parent: @private, name: "Private child", access_mode: "public")
    @secret = private_child.start_topic(@outsider, "Gated discussion", "Restricted words").posts.first
    @secret_photo = image(@secret, "Private picture")
    @hidden = @topic.posts.create!(member: @outsider, body: "Hidden text")
    @hidden_photo = image(@hidden, "Hidden picture")
    hide(@hidden)
    hide(@forum.start_topic(@outsider, "Hidden topic", "Hidden post").posts.first)
    @author.issue_recovery_token!
    PrivateMessage.deliver!(@author, @outsider.id, body: "Personal note", key: SecureRandom.hex(16))
    Composition.new(@author, @topic, body: "Unfinished draft", submission_key: SecureRandom.uuid).save!
  end

  teardown do
    FileUtils.remove_entry_secure(@root.to_s) if @root
  end

  test "portable manifest preserves live forum data, private access rules, source IDs and media without credentials" do
    @author.update!(avatar_version: SecureRandom.hex(12))
    avatar = Avatar.create!(member: @author, jpeg_data: @portrait)
    @directory = @root.join("portable")
    counts = BoardExports::Portable.new(@directory).run
    manifest = JSON.parse(@directory.join("manifest.json").read)
    assert_equal 1, manifest["version"]
    assert_equal true, manifest["private"]
    assert_equal counts, manifest["tables"]
    counts.each { |name, count| assert_equal count, @directory.join(name).readlines.size }
    manifest["sha256"].each do |name, checksum|
      assert_equal checksum, Digest::SHA256.file(@directory.join(name)).hexdigest
    end
    check_integrity
    assert_includes records("forum_grants").pluck("forum_id"), @private.id
    assert_includes records("memberships").pluck("member_id"), @outsider.id
    assert_includes records("posts").pluck("body"), @secret.body
    assert_includes records("posts").pluck("id"), @post.id
    assert_includes records("posts").pluck("subject"), @post.subject
    assert_equal @post.created_at.utc.iso8601(6), records("posts").find { |r| r["id"] == @post.id }.fetch("created_at")
    assert_equal({ "2" => 1 }, records("polls").find { |r| r["id"] == @poll.id }.fetch("counts"))
    [@photo, @secret_photo].each do |image|
      row = records("post_images").find { |r| r["id"] == image.id }
      assert_equal image.post_id, row["post_id"]
      assert_equal @portrait, @directory.join(row["file"]).binread
    end
    assert_equal @portrait, @directory.join("avatar-#{avatar.id}.jpg").binread
    assert_not @directory.join("image-#{@hidden_photo.id}.jpg").exist?
    assert_exclusions
  end

  test "every public URL resolves offline and private media, topics, source and author details are absent" do
    @directory = @root.join("archive")
    counts = BoardExports::Archive.new(@directory).run
    assert_equal 1, counts[:photos]
    assert_includes text_files, "Lakes &amp; &lt;boats&gt;"
    refute_includes text_files, "<boats>"
    assert_equal @portrait, @directory.join("image-#{@photo.id}.jpg").binread
    [@secret_photo, @hidden_photo].each { |image| assert_not @directory.join("image-#{image.id}.jpg").exist? }
    check_integrity
    assert_exclusions
    ["Private", @outsider.name, @secret.body, @secret.topic.title].each { |text| refute_includes text_files, text }
    files = @directory.children.map { |path| path.basename.to_s } - ["SHA256SUMS"]
    seen = []
    queue = ["index.html"]
    until queue.empty?
      name = queue.shift
      next if seen.include?(name)
      seen << name
      assert_includes files, name
      next unless name.end_with?(".html")
      doc = Nokogiri::HTML5.parse(@directory.join(name).read)
      assert_empty doc.css("script,iframe,object,form,base,embed")
      doc.css("[src],[href]").each do |tag|
        filename, anchor = (tag["src"] || tag["href"]).split("#")
        queue << filename unless filename.empty?
        assert doc.at_css("##{anchor}") if anchor
      end
    end
    assert_equal files.sort, seen.sort
    page = Nokogiri::HTML5.parse(@directory.join("topic-#{@topic.id}.html").read)
    assert_equal @photo.alt_text, page.at_css("img")["alt"]
    assert_equal "Hello", page.at_css("strong").text
    assert_includes page.text, "outside · https://example.test/"
    assert_includes page.text, "River (1)"
  end

  test "a second public snapshot rechecks permissions even with an existing request cache" do
    ForumAccess.with_request_cache do
      assert ForumAccess.for(nil).allowed?(@forum, :read)
      @forum.update_column(:access_mode, "members")
      @directory = @root.join("restricted")
      BoardExports::Archive.new(@directory).run
    end
    refute_includes text_files, @forum.name
    refute_includes text_files, "Hello"
    assert_not @directory.join("image-#{@photo.id}.jpg").exist?
  end

  test "neither format writes through a symlink, to the web root, or into an existing directory" do
    link = @root.join("link")
    File.symlink(@root, link)
    [BoardExports::Portable, BoardExports::Archive].each do |format|
      ["relative", @root, link, link.join("via-link"), Rails.public_path.join("forbidden"), @root.join("x/../y")].each do |path|
        assert_raises(BoardExports::InvalidDestination) { format.new(path).run }
      end
    end
    assert_equal [link], @root.children
  end

  private

  def image(post, description)
    PostImage.create!(post: post, member: post.member, alt_text: description, jpeg: @portrait)
  end

  def hide(post)
    PostRemoval.change!(post, actor: @owner, revision: PostRemoval.revision(post), restore: false, reason: "Staff reason")
  end

  def records(name)
    @directory.join("#{name}.jsonl").readlines.map { |line| JSON.parse(line) }
  end

  def text_files
    @text_files ||= @directory.children.reject { |f| f.extname == ".jpg" }.map(&:read).join
  end

  def assert_exclusions
    ["Hidden", "Staff reason", "Unfinished draft", "Personal note", @author.email, @author.password_digest,
      @author.reset_nonce, "password_digest", "otp_secret", "reset_nonce", "submission_key"].each do |text|
      refute_includes text_files, text
    end
  end

  def check_integrity
    assert_equal 0o700, @directory.stat.mode & 0o777
    entries = @directory.join("SHA256SUMS").readlines
    assert_equal @directory.children.length - 1, entries.size
    entries.each do |line|
      digest, name = line.strip.split("  ")
      assert_equal 0o600, @directory.join(name).stat.mode & 0o777
      assert_equal digest, Digest::SHA256.file(@directory.join(name)).hexdigest
    end
  end
end
