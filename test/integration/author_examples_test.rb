require "test_helper"

class AuthorExamplesTest < ActionDispatch::IntegrationTest
  test "the theme in the handbook installs and renders as documented" do
    theme = BoardExtension.install!(examples("theme").first)
    assert_not theme.active?
    theme.switch!(true)
    get root_path
    assert_response :success
    assert_select "html[data-banner=plain][data-skin=classic][data-mark=ruby]"
    get board_theme_path(theme)
    assert_includes response.body, "--skin-lettering:#fff9e6"
  end

  test "the handbook guest notice is visible only in forums and only to guests" do
    guest = BoardExtension.install!(examples("plugin").first)
    guest.switch!(true)
    forum = Category.create!(name: "Club").forums.create!(name: "Dock")
    get root_path
    assert_select "#room-#{guest.id}", count: 0
    get forum_path(forum)
    assert_select "#room-#{guest.id} h2", text: guest.options.fetch("heading")
    sign_in(create_member)
    get forum_path(forum)
    assert_select "#room-#{guest.id}", count: 0
  end

  test "the custom component example needs its server code before installation" do
    skip "A local club_links component is installed" if BoardPlugin.find("club_links")
    assert_raises(BoardExtension::Invalid) { BoardExtension.install!(examples("plugin").last) }
  end

  private

  def examples(kind)
    Rails.root.join("docs", "customising", "#{kind}-authoring.md").read.scan(/^```json\n(.*?)^```$/m).flatten
  end
end
