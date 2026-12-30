require "test_helper"
require_relative "../ops/notice_fixture"
require_relative "../ops/activity_fixture"
require_relative "../ops/help_fixture"
require_relative "../ops/calendar_fixture"

class MoveRestoreGuideTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_member(name: "Host", role: "owner")
    @records = {
      ImportedNoticeRecord => NoticeFixture.rows, ImportedCalendarRecord => CalendarFixture.rows,
      ImportedActivityRecord => ActivityFixture.rows, ImportedHelpRecord => HelpFixture.rows
    }
    @records.each do |model, entries|
      entries.each { |row| model.import!(row, source: "central-club") }
    end
  end

  test "owners choose one compatible copy for each destination and can review originals" do
    sign_in @owner
    destinations = {
      "phpbb30" => {}, "phpbb31" => { "notices" => ["e1" * 16] },
      "phpbb32" => { "notices" => ["e2" * 16] }, "phpbb33" => { "notices" => ["e3" * 16] },
      "smf20" => { "activity" => ["a" * 32, "b" * 32], "holidays" => ["a" * 32, "b" * 32] },
      "smf21" => { "activity" => ["a" * 32, "b" * 32], "holidays" => ["a" * 32, "b" * 32] },
      "mybb18" => { "activity" => ["c" * 32], "help" => ["c2" * 16] }
    }
    destinations.each do |engine, options|
      url = { engine: engine, direction: "out" }
      get guide_admin_transfer_path(**url)
      assert_response :success
      assert_includes response.headers["Cache-Control"], "no-store"
      assert_select ".move-restore fieldset", count: options.size
      assert_select ".move-restore input[value=''][checked]", count: options.size
      assert_empty css_select(".move-guide pre").map(&:text).grep(/RESTORE_/)
      assert_private
      options.each do |name, ids|
        assert_equal ids.sort, css_select("input[name='restore[#{name}]']").map { |node| node["value"] }.reject(&:empty?).sort
      end
      review = css_select(".move-copy a").map { |node| node["href"] }
      assert_equal options.values.flatten.size, review.size
      review.each do |link|
        get link
        assert_response :success
      end
      next if options.empty?

      selection = options.transform_values(&:last)
      get guide_admin_transfer_path(**url, restore: selection, keep: %w[image_originals])
      assert_response :success
      assert_select ".move-restore input[checked]", count: options.size
      assert_select ".move-restore input[value=''][checked]", count: 0
      commands = css_select(".move-guide pre").map(&:text)
      assert_equal 6, commands.length
      assert_includes commands.first, "export PRESERVE_IMAGE_ORIGINALS=yes"
      options.each do |name, ids|
        variable = { "holidays" => "HOLIDAY", "notices" => "NOTICE" }.fetch(name, name.upcase)
        setting = "export RESTORE_#{name.upcase}=yes #{variable}_CATALOG=#{ids.last}"
        assert_includes commands[3], setting
        assert_equal 1, commands.join("\n").scan(setting).size
      end
      assert_private
      get css_select("a[download]").sole["href"]
      assert_response :success
      assert_equal "text/plain", response.media_type
      assert_includes response.headers["Cache-Control"], "no-store"
      commands.each { |command| assert_includes response.body.gsub(/^    /, ""), command }
      assert_private
      get guide_admin_transfer_path(**url, restore: options.transform_values { "" }, format: :txt)
      assert_response :success
      refute_match(/export RESTORE_/, response.body)
    end
  end

  test "identical saved copies from a second import produce one choice" do
    HelpFixture.rows.each { |row| ImportedHelpRecord.import!(row, source: "second") }
    sign_in @owner
    get guide_admin_transfer_path(direction: "out", engine: "mybb18")
    assert_response :success
    assert_select "input[value=?]", "c2" * 16, count: 1
  end

  test "no missing, stale or incompatible copy can produce restoration commands" do
    sign_in @owner
    bad = ["help", { "help" => "c2" * 16 }, { "holidays" => "c" * 32 }, { "activity" => "c" * 32 },
      { "holidays" => "z" * 32 }, { "activity" => "d" * 32 }, { "holidays" => ["a" * 32] },
      { "holidays" => "a" * 32 + "\n" }, { "holidays" => { "id" => "a" * 32 } }]
    bad.each do |restore|
      get guide_admin_transfer_path(direction: "out", engine: "smf21", restore: restore, format: :txt)
      assert_response :not_found
      assert_empty response.body
    end
    get guide_admin_transfer_path(direction: "in", engine: "smf20", restore: { activity: "a" * 32 })
    assert_response :not_found
    get guide_admin_transfer_path(direction: "out", engine: "phpbb32", restore: { notices: "e1" * 16 })
    assert_response :not_found
  end

  test "offline inventory identifies the same candidates without returning their text" do
    forum = Category.create!(name: "Club").forums.create!(name: "Information", access_mode: "public")
    forum.start_topic(@owner, "Reading", "Books")
    Dir.mktmpdir do |directory|
      path = Pathname.new(directory)
      BoardMove::Export.run(path)
      report = BoardMove::Inventory.report(path)
      choices = report.fetch(:restore_candidates)
      assert_equal 9, choices.size
      assert_equal 1, choices.find { |item| item[:catalog] == "e3" * 16 }[:rows]
      assert_equal 6, choices.find { |item| item[:option] == "help" }[:rows]
      assert_equal %w[smf20 smf21], choices.select { |item| item[:option] == "holidays" }.map { |item| item[:engine] }
      assert_equal [5, 5, 5], choices.select { |item| item[:option] == "activity" }.map { |item| item[:rows] }
      choices.each { |item| assert_equal %i[catalog engine option rows], item.keys.sort }
      refute_includes report.to_json, "Opening hours"
      refute_includes report.to_json, "central-club"
      refute_includes report.to_json, "Borrowing a camera"
    end
  end

  test "the guide never reveals copies to regular members" do
    sign_in create_member(name: "Reader")
    get guide_admin_transfer_path(direction: "out", engine: "mybb18", restore: { help: "c2" * 16 })
    assert_response :forbidden
    refute_includes response.body, "central-club"
  end

  private

  def assert_private
    ["Contact club staff", "Film notes", "Private branch", "Confidential appointment",
      "Private correction", "Borrowing a camera", "Opening hours"].each do |text|
      refute_includes response.body, text
    end
  end
end
