#!/usr/bin/env ruby
# Requires the same synthetic native database settings as forum-move.
require "open3"
require "tmpdir"
require "pathname"
require "securerandom"

abort "Only for a dedicated lab database" unless ENV["DISPOSABLE_TEST"] == "yes" && ENV.fetch("DB_NAME").start_with?("rb_")
tool = File.expand_path("../../bin/forum-backup", __dir__)
File.umask(0o077)

Dir.mktmpdir("native-restore") do |tmp|
  base = Pathname.new(tmp)
  key = base.join("key")
  key.write(SecureRandom.hex(48))
  tree = base.join("installation")
  tree.mkdir
  tree.join("files").mkdir
  photo = tree.join("files", "é" * 85 + ".jpeg")
  photo.binwrite(File.binread(File.expand_path("../fixtures/files/landscape.png", __dir__)))
  env = { "BACKUP_KEY_FILE" => key.to_s, "MEDIA_ROOT" => tree.to_s, "OFFLINE_COPY" => "yes" }
  archive = base.join("board.gpg")
  command = lambda do |*args, expect: true|
    _out, error, status = Open3.capture3(env, tool, *args.map(&:to_s))
    raise "Unexpected archive result (#{error.lines.first.to_s[0, 100]})" unless status.success? == expect
  end
  command.call("create", archive)
  command.call("create", archive, expect: false)
  command.call("unpack", archive, base.join("safe"))
  restored = base.join("safe", "site", "files", photo.basename)
  raise "Files changed" unless restored.binread == photo.binread
  raise "Missing SQL" unless base.join("safe/database.sql").read.include?("CREATE TABLE")
  raise "Unexpected mode" unless (archive.stat.mode & 0o077).zero?
  command.call("unpack", archive, base.join("safe"), expect: false)
  other = base.join("wrong-key")
  other.write(SecureRandom.hex(48))
  env["BACKUP_KEY_FILE"] = other.to_s
  command.call("unpack", archive, base.join("failed"), expect: false)
  env["BACKUP_KEY_FILE"] = key.to_s
  archive.open("r+b") { |file| file.truncate(archive.size - 40) }
  command.call("unpack", archive, base.join("failed"), expect: false)
  raise "Partial unpack leaked" if base.join("failed").exist?
  File.symlink(key, tree.join("unsafe"))
  command.call("create", base.join("unsafe.gpg"), expect: false)
  raise "Unsafe archive created" if base.join("unsafe.gpg").exist?
  puts "Native recovery checks passed, including wrong key, truncation, existing destinations and symlinks."
end
