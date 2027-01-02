require "test_helper"

class ThemeTemplatesTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member
    @forum = Category.create!(name: "Club").forums.create!(name: "Workbench")
    @theme = BoardExtension.start_theme!
    @author = "[name]\n[plugins]"
    @home = "[heading] News & photos\n[recent]\n" + ThemeTemplate::DEFAULTS.fetch("index").sub("[statistics]\n", "")
  end

  test "only an owner may inspect drafts or change a template" do
    sign_in(@reader)
    preview = preview_admin_extension_template_path(@theme, "author")
    assert_no_difference ["BoardExtension.count", "ThemeTemplateVersion.count"] do
      get page
      assert_response :forbidden
      get preview
      assert_response :forbidden
      post preview, params: { source: @author }
      assert_response :forbidden
      patch page, params: { source: @author, revision: revision }
      assert_response :forbidden
      post child_admin_extension_templates_path(@theme)
      assert_response :forbidden
    end
  end

  test "the library, settings and full preview all lead to the editor" do
    sign_in(@owner)
    [admin_extensions_path, edit_admin_extension_path(@theme), preview_admin_extension_path(@theme)].each do |url|
      get url
      assert_select "a[href=?]", page("index"), text: I18n.t("templates.link")
    end
    get page
    assert_select "textarea[name=source]", text: ThemeTemplate::DEFAULTS.fetch("author")
    assert_select ".template-tabs a", count: 3
    assert_select "iframe[sandbox='allow-same-origin']", count: 1
    plugin = BoardExtension.install!(BoardExtension.sample("live-chat"))
    get admin_extension_template_path(plugin, "author")
    assert_response :not_found
    get page("unknown")
    assert_response :not_found
  end

  test "invalid source and stale edits preserve the submitted text without changing the saved copy" do
    sign_in(@owner)
    old = revision
    text = "</textarea><script>alert('no')</script>"
    patch page, params: { source: text, revision: old }
    assert_response :unprocessable_content
    assert_select "#template-source", text: text
    assert_select "script:not([src])", count: 0
    assert_empty @theme.reload.template_overrides
    patch page, params: { source: @author, revision: old }
    assert_redirected_to page
    patch page, params: { source: @author + "\n[line]", revision: old }
    assert_response :unprocessable_content
    assert_includes response.body, I18n.t("templates.errors.stale")
    assert_equal @author, @theme.reload.template_sources["author"]
    patch page, params: { source: ["name"], revision: revision }
    assert_response :unprocessable_content
  end

  test "the private preview uses real discussions, staff tools and a long quote without marking anything read" do
    sign_in(@owner)
    url = preview_admin_extension_template_path(@theme, "author")
    get url
    assert_response :success
    assert_select "blockquote", text: I18n.t("templates.example_quote")
    topic = @forum.start_topic(@reader, "Radio sets", "I fixed the tuning dial.")
    assert_no_difference ["ReadMark.count", "topic.reload.view_count", "Draft.count", "ThemeTemplateVersion.count"] do
      get url
      assert_select "article aside .pixel"
      post url, params: { source: @author, topic: topic.id }
      assert_response :success
      assert_match(/no-store/, response.headers.fetch("Cache-Control"))
      policy = response.headers.fetch("Content-Security-Policy")
      %w[script-src form-action].each { |directive| assert_includes policy, "#{directive} 'none'" }
      assert_includes policy, "frame-ancestors 'self'"
      assert_select "script, .package-preview, article aside .pixel", count: 0
      assert_select "body[inert] article .post-tools"
      assert_select "article .post-author", text: /reader/
      assert_select "article .body", text: /tuning dial/
      post url, params: { source: @author, topic: "example" }
      assert_select "blockquote", text: I18n.t("templates.example_quote")
      post url, params: { source: @author, topic: [topic.id] }
      assert_response :not_found
      post url, params: { source: "[name]" }
      assert_response :unprocessable_content
    end
    assert_empty @theme.reload.template_overrides
  end

  test "unsaved blocks only appear in the frame and saved ones wait for activation" do
    topic = @forum.start_topic(@reader, "Radio sets", "A new case.")
    sign_in(@owner)
    post preview_admin_extension_template_path(@theme, "index"), params: { source: @home }
    assert_select ".template-heading", text: "News & photos"
    assert_select ".template-recent a[href=?]", topic_path(topic)
    assert_select ".board-totals", count: 0
    assert_empty @theme.reload.template_overrides
    patch page("index"), params: { source: @home, revision: revision("index") }
    assert_redirected_to page("index")
    get root_path
    assert_select ".template-heading", count: 0
    assert_select ".board-totals"
    @theme.switch!(true)
    get root_path
    assert_select ".template-heading", text: "News & photos"
    assert_select ".board-totals", count: 0
  end

  test "a guest's recent topics omit private forums and an empty sidebar leaves the board full width" do
    @forum.start_topic(@reader, "Radio sets", "New workshop.")
    staff = @forum.category.forums.create!(name: "Leaders", access_mode: "staff")
    private_topic = staff.start_topic(@owner, "Staff minutes", "Planning the meeting.")
    @theme.configure!(settings: { "design" => { "sidebar" => "right" } },
      artwork: {}, remove: [], revision: @theme.revision)
    editor = ThemeTemplateEditor.new(@theme, "index")
    editor.save!("[announcement]\n[before]\n[recent]\n[forums]\n[sidebar]\n[after]", revision: editor.revision)
    @theme.switch!(true)
    get root_path
    assert_select ".board-columns", count: 0
    assert_select ".template-recent a", text: "Radio sets"
    assert_not_includes response.body, private_topic.title
    sign_in(@owner)
    get root_path
    assert_select ".template-recent a", text: private_topic.title
  end

  test "the live discussion keeps its quote actions when the author and message are rearranged" do
    topic = @forum.start_topic(@reader, "Radio sets", "A new case.")
    sign_in(@owner)
    @theme.switch!(true)
    patch page, params: { revision: revision, source: "[avatar]\n[line]\n#{@author}" }
    message = "[actions]\n[reply]\n[subject]\n[photos]\n[body]\n[files]\n[plugins]\n[line]"
    patch page("message"), params: { revision: revision("message"), source: message }
    get topic_path(topic)
    assert_select "article aside .pixel + hr + .post-author"
    assert_select "article .message .signature .post-actions template.quotation"
    assert_select "article .signature ~ .body", text: /new case/
    assert_select "article .body ~ hr"
    assert_select "article .post-tools"
  end

  test "package review shows new defaults before replacing a locally edited version" do
    sign_in(@owner)
    patch page, params: { source: @author, revision: revision }
    options = @theme.options.merge("templates" => { "index" => @home })
    data = JSON.generate(@theme.manifest.merge("version" => "2.0.0", "options" => options))
    file = Rack::Test::UploadedFile.new(StringIO.new(data), "application/json", true, original_filename: "theme.json")
    post admin_extension_replacement_path(@theme), params: { package: file }
    assert_response :success
    assert_select ".replacement-rows td", text: /News & photos/
    assert_select ".replacement-rows td br"
    assert_includes response.body, I18n.t("templates.local_updates")
    assert_equal @author, @theme.reload.template_sources["author"]
  end

  test "children show the parent diff, revert a single template and restore only their own history" do
    sign_in(@owner)
    post child_admin_extension_templates_path(@theme), params: { child_name: "<bad>" }
    assert_response :unprocessable_content
    assert_empty @theme.template_children
    post child_admin_extension_templates_path(@theme), params: { child_name: "Newsroom" }
    child = @theme.reload.template_children.sole
    assert_equal "Newsroom", child.name
    assert_redirected_to page("index", child)
    child_page = page("author", child)
    patch child_page, params: { source: @author, revision: revision("author", child) }
    patch page, params: { source: "[avatar]\n#{@author}", revision: revision }
    get child_page
    assert_select "#templates-compare[open] [data-different=true]"
    assert_select "#templates-compare td", text: "[avatar]"
    assert_select ".template-tabs a[aria-current] small", text: I18n.t("templates.review")

    delete child_page, params: { revision: revision("author", child) }
    assert_redirected_to child_page
    assert_empty child.reload.template_overrides
    assert_equal @theme.reload.template_sources, child.template_sources
    url = restore_admin_extension_template_path(child, "author")
    [@theme.template_versions.last.id, [child.template_versions.last.id]].each do |foreign_id|
      post url, params: { version: foreign_id, revision: revision("author", child) }
      assert_response :not_found
    end
    post url, params: { version: child.template_versions.last.id, revision: revision("author", child) }
    assert_redirected_to child_page
    assert_equal @author, child.reload.template_sources.fetch("author")
    patch detach_admin_extension_templates_path(child), params: { revision: revision("index", child) }
    assert_redirected_to page("index", child)
    assert_not child.reload.child_theme?
    assert_equal @author, child.template_sources.fetch("author")
  end

  private

  def page(part = "author", theme = @theme)
    admin_extension_template_path(theme, part)
  end

  def revision(part = "author", theme = @theme)
    ThemeTemplateEditor.new(theme.reload, part).revision
  end
end
