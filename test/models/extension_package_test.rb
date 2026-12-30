require "test_helper"

class ExtensionPackageTest < ActiveSupport::TestCase
  test "archives require a single manifest and no unexpected or nested entries" do
    manifest = BoardExtension.sample("press")
    png = Rails.root.join("test/fixtures/files/landscape.png").binread
    entries = [
      { "banner.png" => png },
      { "manifest.json" => manifest, "extra.js" => "hello" },
      { "manifest.json" => manifest, "assets/banner.png" => png },
      { "manifest.json" => manifest, "read.png" => png, "read.jpg" => png },
      { "manifest.json" => manifest, "logo.png" => "<svg/>" },
      { "manifest.json" => BoardExtension.sample("live-chat"), "logo.png" => png },
      { "manifest.json" => manifest, "banner.png" => "z" * 5.megabytes },
      { "manifest.json" => manifest + " " * 16.kilobytes }
    ]
    broken = zip("manifest.json" => manifest)
    inputs = entries.map { |files| zip(files) } + [broken.chop, broken + "junk", "PK\x03\x04", nil, ""]
    inputs.each do |bytes|
      assert_raises(BoardExtension::Invalid) { BoardExtension.install!(bytes) }
    end
    assert_empty BoardExtension.all
    assert_empty ThemeImage.all
  end

  test "manifest validation refuses duplicate keys, invalid colour combinations, and unknown fields" do
    good = BoardExtension.sample("press")
    data = JSON.parse(good)
    invalid = [good.sub("{", '{"api":2,'), good.sub("press", "bad\xff".b), good.sub('"api": 2', '"api": 2.0')]
    [{ "accent" => "#ffffff" }, { "stripe" => "#111111" }, { "link" => "#ffffff" }, { "font" => "custom" },
      { "banner" => "other" }, { "lettering" => data.dig("options", "surface") }, { "script" => "" }].each do |fields|
      invalid << data.merge("options" => data["options"].merge(fields)).to_json
    end
    invalid.each do |bytes|
      assert_raises(BoardExtension::Invalid) { ExtensionPackage.new(bytes) }
    end
  end

  test "server components have stable names, scoped hooks and no selectable template path in JSON" do
    assert_raises(ArgumentError) { BoardPlugin.register("chat", partial: "boards/notice") }
    assert_raises(ArgumentError) { BoardPlugin.register("extra", partial: "../other") }
    assert_raises(ArgumentError) { BoardPlugin.register("extra", partial: "boards/other", locations: %w[admin]) }
    data = JSON.parse(BoardExtension.sample("recent-topics"))
    [{ "component" => "boards/notice" }, { "partial" => "boards/chat" }, { "lines" => 13 },
      { "lines" => 1.5 }, { "audience" => "bots" }, { "hook" => "account" }].each do |fields|
      assert_raises(BoardExtension::Invalid) do
        ExtensionPackage.new(data.merge("options" => data["options"].merge(fields)).to_json)
      end
    end
  end

  private

  def zip(entries)
    Zip::OutputStream.write_buffer do |output|
      entries.each do |name, bytes|
        output.put_next_entry(name)
        output.write(bytes)
      end
    end.string
  end
end
