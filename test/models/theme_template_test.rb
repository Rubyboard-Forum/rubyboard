require "test_helper"

class ThemeTemplateTest < ActiveSupport::TestCase
  AUTHOR = "[name]\n[plugins]"
  INDEX = "[heading] News & photos\n" + ThemeTemplate::DEFAULTS.fetch("index")

  test "only named slots and optional heading text survive a round trip" do
    ThemeTemplate::DEFAULTS.each do |part, source|
      assert_equal source, ThemeTemplate.new(part, source.gsub("\n", "\r\n")).source
      ThemeTemplate::REQUIRED.fetch(part).each do |slot|
        assert_raises(BoardExtension::Invalid) { ThemeTemplate.new(part, source.sub("[#{slot}]", "")) }
      end
    end
    assert_equal INDEX, ThemeTemplate.new("index", "  #{INDEX}\n\n").source
    [
      { "unknown" => INDEX }, { "index" => nil }, { "index" => [INDEX] },
      { "index" => INDEX.sub("[heading]", "[heading] <b>News</b>") },
      { "index" => INDEX.sub("[heading]", "[heading] <%= current_member %>") },
      { "index" => INDEX.sub("[heading]", "[heading] [forums]") },
      { "index" => INDEX.sub("News", "a" * 71) },
      { "index" => INDEX.sub("News", "\0") },
      { "index" => INDEX.sub("[forums]\n[sidebar]", "[sidebar]\n[forums]") },
      { "index" => INDEX + "\n[recent]\n[recent]" },
      { "author" => AUTHOR + "\n[subject]" }, { "author" => AUTHOR + "\n[name] secret" },
      { "author" => AUTHOR + "\n[../../private]" }, { "author" => AUTHOR + "\n" * 800 },
      { "message" => "<script>alert(0)</script>" }, "author", nil, []
    ].each do |input|
      assert_raises(BoardExtension::Invalid) { ThemeTemplate.validate!(input) }
    end
  end

  test "an uploaded template goes through the same parser as the editor" do
    data = JSON.parse(BoardExtension.sample("common-room"))
    data["options"]["templates"] = { "author" => AUTHOR }
    theme = BoardExtension.install!(JSON.generate(data))
    assert_equal AUTHOR, theme.template_sources.fetch("author")
    data["options"]["templates"]["index"] = "[forums]"
    assert_raises(BoardExtension::Invalid) { ExtensionPackage.new(JSON.generate(data)) }
  end

  test "a child inherits per template while independent copies and exported artwork travel on their own" do
    parent = BoardExtension.install!(BoardExtension.sample("tactical"))
    child = parent.copy!(as_child: true)
    assert_not child.live?
    assert_raises(BoardExtension::Invalid) { child.copy!(as_child: true) }
    assert_raises(BoardExtension::Invalid) { parent.remove! }
    assert_raises(BoardExtension::Invalid) { ExtensionReplacement.new(child, BoardExtension.sample("tactical")) }

    edit(parent, "index", INDEX)
    edit(child, "author", AUTHOR)
    assert_equal({ "author" => AUTHOR, "index" => INDEX }, child.reload.template_sources)
    copy = child.copy!
    assert_not copy.child_theme?
    assert_empty copy.template_versions
    assert_equal child.template_sources, copy.template_sources
    format, bytes = ExtensionPackage.download(child)
    assert_equal "zip", format
    exported = ExtensionPackage.new(bytes)
    assert_equal child.template_sources, exported.manifest.dig("options", "templates")
    assert_equal parent.theme_images.pluck(:slot).sort, exported.images.keys.sort
    assert_not_includes exported.manifest.to_json, "template_parent_id"

    revised = INDEX.sub("News", "Letters")
    edit(parent, "index", revised)
    assert_equal revised, child.reload.template_sources.fetch("index")
    assert_equal INDEX, copy.reload.template_sources.fetch("index")
    child.detach_templates!(revision: editor(child, "index").revision)
    parent.remove!
    assert_not child.reload.child_theme?
    assert_equal({ "author" => AUTHOR, "index" => revised }, child.template_sources)
    assert_equal 1, child.template_versions.count
    child.remove!
    assert_empty ThemeTemplateVersion.where(board_extension_id: child.id)
    imported = BoardExtension.install!(bytes)
    assert_equal copy.template_sources, imported.template_sources
    assert_not imported.child_theme?
  end

  test "a parent edit invalidates an open child form and never overwrites a local change" do
    parent = BoardExtension.start_theme!
    child = parent.copy!(as_child: true)
    page = editor(child, "author")
    original = page.revision
    page.save!(page.source, revision: original)
    assert_empty child.reload.template_overrides
    edit(parent, "author", AUTHOR)
    assert_raises(BoardExtension::Invalid) { page.save!(AUTHOR, revision: original) }
    edit(child, "author", "[avatar]\n#{AUTHOR}")
    assert_not editor(child, "author").changed?
    edit(parent, "author", "#{AUTHOR}\n[stats]")
    page = editor(child, "author")
    assert page.changed?
    assert_equal "[avatar]\n#{AUTHOR}", page.source
    page.save!(page.source, revision: page.revision)
    assert_not editor(child, "author").changed?
  end

  test "an update preserves local changes and flags the new base version" do
    owner = create_member(role: "owner")
    parent = BoardExtension.start_theme!
    child = parent.copy!(as_child: true)
    edit(parent, "author", AUTHOR)
    edit(child, "index", INDEX)
    data = JSON.generate(parent.manifest.merge("version" => "2.0.0"))
    child.offer!(true, revision: child.revision)
    assert_raises(BoardExtension::Invalid) { ExtensionReplacement.new(parent, data) }
    child.offer!(false, revision: child.revision)
    update = ExtensionReplacement.new(parent, data)
    update.apply!(owner, update.confirmation(owner))
    assert editor(parent, "author").changed?
    assert editor(child, "index").changed?
    assert_equal AUTHOR, editor(child, "author").source
    assert_equal "2.0.0", editor(child, "index").base_version
  end

  test "editing an old palette cannot produce an unusable download" do
    data = BoardExtension.start_theme!.manifest.deep_dup
    data.merge!("api" => 1, "slug" => "heritage")
    data["options"] = data["options"].slice(*ThemePalette::BASE)
    data["options"]["accent"] = "#ffffff"
    theme = BoardExtension.install!(JSON.generate(data))
    assert_raises(BoardExtension::Invalid) { edit(theme, "index", INDEX) }
    assert_empty theme.reload.template_overrides
    theme.configure!(settings: { "accent" => "#183a64" }, artwork: {}, remove: [], revision: theme.revision)
    edit(theme, "index", INDEX)
    assert_raises(BoardExtension::Invalid) { ExtensionReplacement.new(theme, JSON.generate(data)) }
    package = ExtensionPackage.new(ExtensionPackage.download(theme).last)
    assert_equal INDEX, package.manifest.dig("options", "templates", "index")
  end

  test "history keeps ten earlier versions per template" do
    theme = BoardExtension.start_theme!
    edit(theme, "author", AUTHOR)
    12.times { |i| edit(theme, "index", INDEX.sub("News", "Issue #{i}")) }
    assert_equal 1, editor(theme, "author").history.count
    history = editor(theme, "index").history
    assert_equal 10, history.count
    assert_includes history.first.source, "Issue 10 "
    assert_includes history.last.source, "Issue 1 "
  end

  private

  def editor(theme, part)
    ThemeTemplateEditor.new(theme.reload, part)
  end

  def edit(theme, part, source)
    page = editor(theme, part)
    page.save!(source, revision: page.revision)
  end
end
