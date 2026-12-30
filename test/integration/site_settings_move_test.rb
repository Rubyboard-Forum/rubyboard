require "test_helper"

class SiteSettingsMoveTest < ActiveSupport::TestCase
  setup do
    @root = Pathname.new(Dir.mktmpdir).realpath
    @snapshot = { "name" => "Darkroom & Café", "tagline" => "The 35mm club", "announcement" => "Meet on Sunday.\nBring a print.",
      "posts_per_page" => 16, "topics_per_page" => 33, "offset" => -210, "dst" => 1 }
  end

  teardown { FileUtils.remove_entry_secure(@root.to_s) }

  test "settings are staged once, stay private during rehearsal, and require explicit owner choices" do
    local = BoardSetting.create!(name: "New club", tagline: "Staging", abuse_contact_email: "private@example.test",
      read_only: true, review_first_post: true, links_per_post: 2, posts_per_minute: 3)
    before = local.attributes
    path = package("original", @snapshot)
    trial = BoardMove::Import.new(path, source: "club")
    assert_no_difference %w[ImportedSiteSetting.count BoardSetting.count MoveReceipt.count] do
      trial.run
    end
    BoardMove::StagedImport.new(path, source: "club").resume!(apply: trial.approval, batch_size: 1)
    assert_equal before, local.reload.attributes
    assert_equal 1, MoveReceipt.sole.retained("site_settings")
    imported = ImportedSiteSetting.sole
    assert_equal @snapshot, imported.fields
    refute_includes imported.fields_before_type_cast, "Darkroom"
    assert_equal "UTC-02:30", imported.proposals["time_zone"]
    assert_empty imported.proposals.keys & %w[read_only abuse_contact_email review_first_post posts_per_minute links_per_post]
    revision = local.revision
    assert_raises(ImportedSiteSetting::Invalid) { imported.apply!(keys: %w[name read_only], revision: revision) }
    assert_equal before, local.reload.attributes
    settings = imported.apply!(keys: %w[tagline posts_per_page time_zone], revision: revision)
    assert_equal ["New club", "The 35mm club", 16, "UTC-02:30"], settings.values_at(:name, :tagline, :posts_per_page, :time_zone)
    assert_raises(ImportedSiteSetting::Conflict) { imported.apply!(keys: ["name"], revision: revision) }
    assert_equal before.except("tagline", "posts_per_page", "time_zone", "updated_at", "lock_version"),
      settings.reload.attributes.except("tagline", "posts_per_page", "time_zone", "updated_at", "lock_version")

    first = export("effective")
    assert_equal "New club", first.dig("fields", "name")
    assert_equal "The 35mm club", first.dig("fields", "tagline")
    assert_equal(-150, first.dig("fields", "offset"))
    refute_match(/private@example|read_only|review_first_post|links_per_post|posts_per_minute/, @root.join("effective/records.jsonl").read)
    assert_equal @snapshot, export("preserved", source: "club")["fields"]
    assert_raises(BoardMove::Invalid) { export("unknown", source: "missing") }
  end

  test "migrating multiple communities keeps each original separate from the live board" do
    %w[birds bikes].each_with_index do |source, i|
      fields = { "name" => source.capitalize, "zone" => "Europe/Madrid", "topics_per_page" => 201 + i }
      path = package(source, fields)
      trial = BoardMove::Import.new(path, source: source)
      trial.run
      assert trial.issues.any? { |issue| issue["kind"] == "site_settings" }
      BoardMove::Import.new(path, source: source).run(apply: trial.approval)
      assert_equal fields, export("return#{i}", source: source)["fields"]
    end
    assert_empty BoardSetting.all
    assert_equal 2, ImportedSiteSetting.count
    birds = ImportedSiteSetting.find_by!(source: "birds")
    assert_equal({ "name" => "Birds", "time_zone" => "Madrid" }, birds.proposals)
    assert_raises(ImportedSiteSetting::Invalid) { birds.apply!(keys: ["topics_per_page"], revision: "new") }
    assert_empty BoardSetting.all
    assert_equal "Birds", birds.apply!(keys: ["name"], revision: "new").name
    assert_equal "Bikes", export("second", source: "bikes").dig("fields", "name")
    assert_equal "Birds", export("live").dig("fields", "name")
  end

  test "legacy switches, duplicate settings and malformed values cannot enter a board" do
    [{ "name" => "" }, { "zone_label" => "Belfast" }, { "offset" => 120 }, { "zone" => "../zone" },
      { "zone" => "UTC", "offset" => 30, "dst" => 0 }, { "name" => "one\ntwo" }, { "posts_per_page" => "10" },
      { "announcement" => "x" * 4001 }, { "registration" => "active" }, { "abuse_contact_email" => "test@example.test" },
      { "read_only" => false }, { "mailer" => {} }, { "posts_per_minute" => 15 }, { "links_per_post" => 6 }].each_with_index do |bad, index|
      path = package("bad#{index}", bad)
      assert_raises(BoardMove::Invalid) { BoardMove::Import.new(path, source: "test").run }
    end
    repeated = package("double", @snapshot, @snapshot)
    assert_raises(BoardMove::Invalid) { BoardMove::Import.new(repeated, source: "test").run }
    assert_empty ImportedSiteSetting.all
    assert_empty BoardSetting.all
    assert_empty Member.all
    assert_empty MoveReceipt.all
  end

  private

  def export(name, source: nil)
    target = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    counts = BoardMove::Export.run(target, settings_source: source)
    assert_equal 1, counts.fetch("site_settings")
    data = nil
    BoardMove::Package.new(target).each { |row| data = row if row["type"] == "site_settings" }
    data
  end

  def package(name, *settings)
    path = @root.join(name).tap { |dir| dir.mkdir(0o700) }
    BoardMove::Package.new(path).write("mybb18") do |out|
      BoardTransfer.new_file(out.discussions) do |file|
        records = BoardTransfer::Writer.new(file, "mybb18")
        records.add("forum", id: 1, name: "Gallery")
        records.add("topic", id: 2, title: "Lakeside walk", pinned: false, locked: false)
        records.add("post", id: 11, author: 17, name: "Reader", time: 1_590_000_000, body: "Evening")
        records.finish
      end
      out.add("section", id: 1, name: "Club", position: 1)
      out.add("branch", id: 1, section: 1, parent: 0, position: 1, description: "", access: "staff")
      out.add("member", id: 17, name: "Reader", time: 1_589_999_999, signature: "", status: "active")
      settings.each { |fields| out.add("site_settings", fields: fields, engine: "mybb18") }
    end
    path
  end
end
