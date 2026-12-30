# frozen_string_literal: true

require "minitest/autorun"
require "bundler"
require "digest"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "zip"
require_relative "../../ops/plugin_archive"

class PluginToolTest < Minitest::Test
  SOURCE = File.expand_path("../..", __dir__)
  RELEASE = ENV.fetch("PLUGIN_TEST_RELEASE", SOURCE)
  SAMPLES = ENV["PLUGIN_TEST_SAMPLES"]
  SLUG = "practice-addon"

  def setup
    @root = Dir.mktmpdir("plugin-test-")
    %w[Gemfile Gemfile.lock .ruby-version].each { |name| FileUtils.copy_file(File.join(RELEASE, name), File.join(@root, name)) }
    %w[bin ops addons].each { |name| Dir.mkdir(File.join(@root, name)) }
    FileUtils.cp(File.join(SOURCE, "bin/plugin"), File.join(@root, "bin/plugin"))
    %w[plugin_archive.rb plugin_installation.rb].each do |name|
      FileUtils.copy_file(File.join(SOURCE, "ops", name), File.join(@root, "ops", name))
    end
    @archive = File.join(@root, "practice.zip")
    @target = File.join(@root, "addons", SLUG)
  end

  def teardown
    FileUtils.remove_entry_secure(@root)
  end

  def test_inspect_and_install_do_not_evaluate_package_code_or_boot_rails
    code = "raise 'The installer ran addon.rb'\n"
    write_zip(files(code: code).merge("#{SLUG}/assets/#{SLUG}/style.css" => "p { color: red }\n"))
    stdout, stderr, status = cli("inspect", @archive)
    assert status.success?, stderr
    assert_includes stdout, digest(@archive)
    assert_includes stdout, "assets/#{SLUG}/style.css"
    refute File.exist?(@target)
    output, failure, installed = cli("install", @archive, "--sha256", digest(@archive).upcase)
    assert installed.success?, failure
    assert_includes output, "Add to board"
    assert_equal code, File.read(File.join(@target, "addon.rb"))
    assert_equal 0o644, File.stat(File.join(@target, "addon.rb")).mode & 0o777
    assert_empty Dir.glob(File.join(@root, "addons/.plugin-*"))
  end

  def test_checksum_is_required_and_a_mismatch_keeps_addons_empty
    write_zip(files)
    assert_failure(/Usage/, "install", @archive)
    assert_failure(/SHA-256 does not match/, "install", @archive, "--sha256", "0" * 64)
    assert_empty Dir.children(File.join(@root, "addons"))
  end

  def test_existing_directory_and_link_are_never_replaced
    write_zip(files)
    Dir.mkdir(@target)
    assert_failure(/already exists/, "install", @archive, "--sha256", digest(@archive))
    assert_empty Dir.children(@target)
    Dir.rmdir(@target)
    outside = File.join(@root, "outside")
    File.symlink(outside, @target)
    assert_failure(/already exists/, "install", @archive, "--sha256", digest(@archive))
    assert_equal outside, File.readlink(@target)
    refute File.exist?(outside)
    assert_empty Dir.glob(File.join(@root, "addons/.plugin-*"))
  end

  def test_linked_inputs_and_destination_parent_are_refused
    write_zip(files)
    linked = File.join(@root, "linked.zip")
    File.symlink(@archive, linked)
    assert_failure(/no symbolic links/, "inspect", linked)
    File.unlink(linked)
    File.link(@archive, linked)
    assert_failure(/regular, unlinked/, "inspect", linked)
    File.unlink(linked)
    old_addons = File.join(@root, "original-addons")
    File.rename(File.join(@root, "addons"), old_addons)
    File.symlink(old_addons, File.join(@root, "addons"))
    assert_failure(/real directory/, "install", @archive, "--sha256", digest(@archive))
    assert_empty Dir.children(old_addons)
  end

  def test_unknown_paths_backslashes_and_folders_outside_the_slug_are_refused
    names = ["#{SLUG}/../other.rb", "#{SLUG}\\addon.rb", "other/model.rb", "#{SLUG}/.git/config",
      "#{SLUG}/controllers/shared/file.rb", "#{SLUG}/assets/#{SLUG}/binary.exe",
      "#{SLUG}/assets/#{SLUG}/one/two/three/four/five/six/deep.svg"]
    names.each do |name|
      write_zip(files.merge(name => "fixture"))
      assert_failure(/ZIP contains/, "install", @archive, "--sha256", digest(@archive))
      assert_empty Dir.children(File.join(@root, "addons"))
    end
  end

  def test_duplicate_entry_case_collision_and_repeated_json_keys_are_rejected
    write_zip(files.to_a + [["#{SLUG}/addon.rb", "fixture duplicate\n"]], allow_duplicates: true)
    assert_failure(/duplicate path/, "inspect", @archive)
    write_zip(files.merge("#{SLUG}/assets/#{SLUG}/Icons/a.svg" => "first", "#{SLUG}/assets/#{SLUG}/icons/b.svg" => "second"))
    assert_failure(/conflicting spellings/, "inspect", @archive)
    duplicate = manifest.sub('{"api":2', '{"api":2,"api":2')
    write_zip(files(manifest_data: duplicate))
    assert_failure(/repeated key/, "inspect", @archive)
  end

  def test_archive_symlinks_and_mismatched_names_are_rejected
    symlink_dir = File.join(@root, "files")
    FileUtils.mkdir_p(File.join(symlink_dir, SLUG))
    files.each { |name, data| File.binwrite(File.join(symlink_dir, name), data) }
    File.symlink("README.md", File.join(symlink_dir, SLUG, "assets"))
    with_classic_zip do
      Zip::File.open(@archive, create: true) do |zip|
        files.each_key { |name| zip.add(name, File.join(symlink_dir, name)) }
        zip.add("#{SLUG}/assets", File.join(symlink_dir, SLUG, "assets"))
      end
    end
    assert_failure(/linked|unsupported/, "inspect", @archive)

    write_zip(files)
    data = File.binread(@archive)
    local = data.index("#{SLUG}/addon.rb")
    data[local, SLUG.bytesize] = "z" * SLUG.bytesize
    File.binwrite(@archive, data)
    assert_failure(/local header disagrees/, "inspect", @archive)
  end

  def test_truncation_corrupt_data_and_oversized_member_leave_no_staging_files
    write_zip(files)
    data = File.binread(@archive)
    File.binwrite(@archive, data.byteslice(0...-1))
    assert_failure(/invalid size|complete end/, "inspect", @archive)
    corrupt = data.dup
    first_payload = 30 + corrupt.byteslice(26, 4).unpack("v2").sum
    corrupt.setbyte(first_payload, corrupt.getbyte(first_payload) ^ 1)
    File.binwrite(@archive, corrupt)
    assert_failure(/could not be read|checksum is invalid/, "install", @archive, "--sha256", digest(@archive))
    write_zip(files.merge("#{SLUG}/README.md" => "x" * (8 * 1024 * 1024 + 1)))
    assert_failure(/size limit/, "install", @archive, "--sha256", digest(@archive))
    assert_empty Dir.children(File.join(@root, "addons"))
  end

  def test_two_installs_cannot_both_claim_the_same_destination
    write_zip(files)
    results = Array.new(2) { Thread.new { cli("install", @archive, "--sha256", digest(@archive)) } }.map(&:value)
    assert_equal 1, results.count { |_, _, status| status.success? }
    loser = results.find { |_, _, status| !status.success? }
    assert_match(/already exists/, loser[1])
    assert_equal [SLUG], Dir.children(File.join(@root, "addons"))
  end

  def test_shipped_pinboard_installs_as_authored
    assert_installs_tree("pinboard", File.join(RELEASE, "addons"))
  end

  if SAMPLES
    test_sample_names = %w[club-diary-plus first-replies].freeze
    test_sample_names.each do |slug|
      define_method("test_#{slug.tr('-', '_')}_installs_as_authored") { assert_installs_tree(slug, SAMPLES) }
    end
  end

  private

  def cli(*arguments)
    path = ENV["BUNDLE_PATH"] || Bundler.settings[:path]
    path = File.expand_path(path, Bundler.root.to_s) if path
    Open3.capture3({ "BUNDLE_GEMFILE" => nil, "BUNDLE_PATH" => path, "RUBYOPT" => nil,
      "RUBYBOARD_ADDONS" => "never-load-rails-here" },
      Gem.ruby, File.join(@root, "bin/plugin"), *arguments, chdir: @root)
  end

  def assert_failure(message, *arguments)
    _, error, status = cli(*arguments)
    refute status.success?
    assert_match message, error
  end

  def manifest
    JSON.generate(api: 2, kind: "plugin", slug: SLUG, name: "Practice add-on", version: "1.0.0",
      options: { component: "practice_addon", hook: "before_forums", audience: "members", heading: "Test", text: "" })
  end

  def files(code: "# Fixture only\n", manifest_data: manifest)
    { "#{SLUG}/manifest.json" => manifest_data, "#{SLUG}/addon.rb" => code }
  end

  def write_zip(entries, allow_duplicates: false)
    with_classic_zip(allow_duplicates: allow_duplicates) do
      buffer = Zip::OutputStream.write_buffer do |output|
        entries.each do |name, bytes|
          output.put_next_entry(name)
          output.write(bytes)
        end
      end
      File.binwrite(@archive, buffer.string)
    end
  end

  def with_classic_zip(allow_duplicates: false)
    old_zip64, old_duplicates = Zip.write_zip64_support, Zip.allow_duplicate_entry_names
    Zip.write_zip64_support = false
    Zip.allow_duplicate_entry_names = allow_duplicates
    yield
  ensure
    Zip.write_zip64_support = old_zip64
    Zip.allow_duplicate_entry_names = old_duplicates
  end

  def assert_installs_tree(slug, source)
    origin = File.join(source, slug)
    entries = Dir.glob("**/*", base: origin).filter_map do |name|
      path = File.join(origin, name)
      ["#{slug}/#{name}", File.binread(path)] if File.file?(path)
    end
    write_zip(entries)
    stdout, stderr, inspected = cli("inspect", @archive)
    assert inspected.success?, stderr
    assert_includes stdout, "(#{slug})"
    _, failure, installed = cli("install", @archive, "--sha256", digest(@archive))
    assert installed.success?, failure
    assert_equal tree(origin), tree(File.join(@root, "addons", slug)), slug
  end

  def digest(file) = Digest::SHA256.file(file).hexdigest

  def tree(root)
    Dir.glob("**/*", base: root).sort.to_h do |name|
      path = File.join(root, name)
      [name, File.directory?(path) ? :directory : digest(path)]
    end
  end
end
