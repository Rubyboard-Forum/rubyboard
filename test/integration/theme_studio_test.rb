require "test_helper"

class ThemeStudioTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @reader = create_member
    @forum = Category.create!(name: "Club").forums.create!(name: "Workbench")
    @topic = @forum.start_topic(@reader, "Radio sets", "I fixed the tuning dial.")
  end

  def sample_themes
    I18n.t("extensions.samples.themes").keys.map(&:to_s)
  end

  test "a new design starts private with all the bundled layouts, switches and image fields" do
    sign_in(@owner)
    get admin_extensions_path
    assert_select "#themes .sample-shot img", count: sample_themes.size
    assert_select "#plugins .sample-links", count: 15
    assert_difference "BoardExtension.count", 2 do
      2.times { post admin_extensions_path, params: { start: "theme" } }
    end
    theme = BoardExtension.last
    assert_redirected_to edit_admin_extension_path(theme)
    assert_not_equal BoardExtension.first.slug, theme.slug
    assert_not theme.active?
    follow_redirect!
    assert_select "#try-layout option", count: sample_themes.size + 2
    assert_select "#try-layout option[selected][disabled]", text: I18n.t("design.current")
    choices = css_select(".studio-choices").sole
    assert_equal theme.options, JSON.parse(choices["data-saved"])
    starters = JSON.parse(choices["data-looks"])
    assert_equal sample_themes.sort, starters.keys.sort
    starters.each do |slug, settings|
      assert_equal ExtensionPackage.new(BoardExtension.sample(slug)).manifest.fetch("options"), settings
    end
    ThemeDesign::CHOICES.each do |part, values|
      select = css_select("select[data-part='#{part}']").sole
      assert_equal "extension_settings[design][#{part}]", select["name"]
      assert_equal values, select.css("option").map { |option| option["value"] }
      assert_equal values.first, select.css("option[selected]").sole["value"]
    end
    ThemeImage::SLOTS.each { |slot| assert_select "input[name=?][type=file]", "artwork[#{slot}]" }
  end

  test "the editor and the server use the same picture limits and translated contrast warnings" do
    theme = BoardExtension.install!(BoardExtension.sample("common-room"))
    sign_in(@owner)

    %w[en es-ES].each do |language|
      @owner.update!(locale: language)
      get edit_admin_extension_path(theme)
      assert_response :success
      links = css_select(".studio-shortcuts a")
      assert_equal 5, links.size
      links.each { |link| assert_select "#{link['href']}[tabindex='-1']", count: 1 }
      assert_select ".package-copy button[type=submit]"
      assert_select ".studio-pages button[type=button][data-sample-page]", count: 3
      assert_select ".studio-pages button[aria-pressed=true][data-sample-page=home]"
      ThemeImage::SLOTS.each { |slot| assert_select "#studio-example canvas[data-picture=?]", slot }
      assert_select ".package-pending[hidden][href='#package-actions']"
      assert_select ".theme-artwork[data-limit=?][data-pixels=?][data-side=?]",
        BoardExtension::MAX_SIZE.to_s, BoardImage::MAX_PIXELS.to_s, BoardImage::MAX_SIDE.to_s
      assert_select "[data-slot] .artwork-choice[hidden] button[type=button]", count: ThemeImage::SLOTS.size
      assert_select "#studio-example canvas[data-picture=banner][hidden]"
      palette = css_select(".colour-well").sole
      assert_equal ThemePalette::CONTRAST.as_json, JSON.parse(palette["data-contrast"])
      warnings = JSON.parse(palette["data-help"])
      assert_equal I18n.t!("extensions.contrast_help", locale: language).stringify_keys, warnings

      { accent: "#ffffff", highlight: "#ffffff", link: theme.options.fetch("surface"),
        lettering: theme.options.fetch("surface") }.each do |field, bad_colour|
        option = field == :link ? "link_surface" : field.to_s
        patch configure_admin_extension_path(theme), params: {
          revision: theme.revision, extension_settings: { field => bad_colour }
        }
        assert_response :unprocessable_content
        assert_select "[role=alert]", text: warnings.fetch(option)
        assert_not_equal bad_colour, theme.reload.options[field.to_s]
      end
    end
  end

  test "a nameplate follows the contrast check colour when changing a photographic theme" do
    sign_in(@owner)
    theme = BoardExtension.install!(BoardExtension.sample("vinyl"))
    get preview_admin_extension_path(theme)
    assert_select "html[data-backing=none]"
    assert theme.theme_images.exists?(slot: "banner")

    %w[common-room night-shift field-notes].each do |slug|
      settings = BoardExtension.sample_theme_options(slug)
      settings.fetch("design")["backing"] = "panel"
      reference = ThemePalette::BANNER_BACKGROUNDS.fetch(settings.fetch("banner"))
      expected = settings.fetch(reference, reference)

      patch configure_admin_extension_path(theme), params: {
        revision: theme.reload.revision, extension_settings: settings, after_save: "preview"
      }
      assert_redirected_to preview_admin_extension_path(theme)
      follow_redirect!
      assert_select "html[data-backing=panel]"
      get board_theme_path(theme)
      assert_includes response.body, "--skin-title-background:#{expected};"
      assert_includes response.body, "background-image:url("
      get download_admin_extension_path(theme)
      assert_equal settings, ExtensionPackage.new(response.body.b).manifest["options"]
    end
  end

  test "mixing looks preserves the name and the uploaded artwork, previews do not count as reads" do
    sign_in(@owner)
    theme = BoardExtension.install!(BoardExtension.sample("vinyl"))
    previous = theme.theme_images.pluck(:slot, :digest).to_h
    assert previous.any?
    settings = BoardExtension.sample_theme_options("common-room")
    settings["design"].merge!("index" => "tiles", "topics" => "stream", "icons" => "radio", "authors" => "top", "sidebar" => "right")
    patch configure_admin_extension_path(theme), params: {
      revision: theme.revision, extension_settings: settings, after_save: "preview"
    }
    assert_redirected_to preview_admin_extension_path(theme)
    follow_redirect!
    assert_select "html[data-index=tiles][data-icons=radio][data-sidebar=right]"
    assert_select ".package-preview a[href=?]", forum_path(@forum, theme_preview: theme.id)
    assert_select ".package-preview a[href=?]", topic_path(@topic, theme_preview: theme.id)
    assert_equal previous, theme.reload.theme_images.pluck(:slot, :digest).to_h
    assert_equal "The Crate", theme.name
    assert_not theme.active?
    assert_no_difference ["@topic.reload.view_count", "ReadMark.count"] do
      get forum_path(@forum, theme_preview: theme.id)
      assert_select "html[data-topics=stream]"
      get topic_path(@topic, theme_preview: theme.id)
      assert_select "html[data-authors=top]"
      assert_select ".package-preview"
    end
    get root_path
    assert_select "html[data-skin]", count: 0
    get download_admin_extension_path(theme)
    assert_equal settings, ExtensionPackage.new(response.body.b).manifest["options"]
    delete session_path
    [nil, @reader].each do |viewer|
      sign_in(viewer) if viewer
      get forum_path(@forum, theme_preview: theme.id)
      assert_response :not_found
      get topic_path(@topic, theme_preview: theme.id)
      assert_response :not_found
      get board_theme_path(theme)
      assert_response :not_found
    end
  end

  test "unknown switches, arbitrary paths and empty values cannot alter a design" do
    sign_in(@owner)
    theme = BoardExtension.start_theme!
    revision = theme.revision
    [{ "url" => "bad" }, { "index" => "../layouts" }, { "icons" => ["radio"] },
      { "sidebar" => "" }, { "icons" => { "gallery" => "on" } }, "abc"].each do |input|
      assert_raises(BoardExtension::Invalid) { ThemeDesign.validate!(input) }
      patch configure_admin_extension_path(theme), params: {
        revision: revision, extension_settings: { design: input, name: "Changed" }
      }
      assert_response :unprocessable_content
      assert_equal revision, theme.reload.revision
    end
    assert_equal ThemeDesign::DEFAULTS, theme.options["design"]
  end

  test "every custom icon has its own CSS rule and survives a round trip" do
    sign_in(@owner)
    theme = BoardExtension.start_theme!
    art = ThemeImage::SLOTS.index_with { Rails.root.join("test/fixtures/files/landscape.png").binread }
    theme.configure!(settings: {}, artwork: art, remove: [], revision: theme.revision)
    assert_equal 11, theme.theme_images.count
    get board_theme_path(theme)
    theme.theme_images.each do |image|
      assert_includes response.body, theme_image_path(theme, image.slot, image.digest)
    end
    format, bytes = ExtensionPackage.download(theme)
    assert_equal "zip", format
    assert_equal ThemeImage::SLOTS.sort, ExtensionPackage.new(bytes).images.keys.sort
    @topic.update!(pinned: true)
    get forum_path(@forum, theme_preview: theme.id)
    assert_select ".list[data-topic-kind=pinned]"
    @topic.update!(locked: true)
    get forum_path(@forum, theme_preview: theme.id)
    assert_select ".list[data-topic-kind=locked]"
  end
end
