# frozen_string_literal: true

require "fiddle"
require "fileutils"
require "tmpdir"

module BoardPluginTool
  class Installation
    RENAME_NOREPLACE = 1

    def initialize(root)
      @addons = File.join(root, "addons")
    end

    def install(archive)
      raise Invalid, "The project addons directory must be a real directory." unless File.realpath(@addons) == @addons

      File.open(@addons, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |directory|
        raise Invalid, "The project addons path must be a real directory." unless directory.stat.directory?

        # Keep all writes attached to the directory we opened. The archive never chooses a target path.
        anchor = "/proc/self/fd/#{directory.fileno}"
        raise Invalid, "Plugin installation requires Linux procfs." unless File.directory?(anchor)

        stage = Dir.mktmpdir(".plugin-", anchor)
        begin
          stage_package(archive, stage)
          verify_directory(directory)
          publish(directory.fileno, File.basename(stage), archive.slug)
          directory.fsync
        ensure
          FileUtils.remove_entry_secure(stage) if File.exist?(stage)
        end
      end
      File.join(@addons, archive.slug)
    end

    private

    def stage_package(archive, stage)
      directories = archive.directories + archive.files.map { |item| File.dirname(item.path) }.reject { |path| path == "." }
      directories = directories.flat_map do |path|
        parts = path.split("/")
        parts.each_index.map { |i| parts.take(i + 1).join("/") }
      end.uniq.sort_by { |path| path.count("/") }
      directories.each do |relative|
        path = File.join(stage, relative)
        Dir.mkdir(path, 0o755)
        File.chmod(0o755, path)
      end
      archive.files.each do |item|
        File.open(File.join(stage, item.path), File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW | File::BINARY, 0o644) do |file|
          file.write(item.data)
          file.chmod(0o644)
          file.fsync
        end
      end
      directories.reverse_each { |path| File.open(File.join(stage, path), "r", &:fsync) }
      File.chmod(0o755, stage)
      File.open(stage, "r", &:fsync)
    end

    def verify_directory(directory)
      named = File.lstat(@addons)
      opened = directory.stat
      unless named.directory? && named.ino == opened.ino && named.dev == opened.dev && File.realpath(@addons) == @addons
        raise Invalid, "The project addons directory changed during installation."
      end
    end

    def publish(fd, source, destination)
      rename = Fiddle::Function.new(Fiddle::Handle::DEFAULT["renameat2"],
        [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT], Fiddle::TYPE_INT)
      return if rename.call(fd, source, fd, destination, RENAME_NOREPLACE).zero?

      errno = Fiddle.last_error
      if errno == Errno::EEXIST::Errno || errno == Errno::ENOTEMPTY::Errno
        raise Invalid, "addons/#{destination} already exists. Keep the existing copy and review the replacement separately."
      end
      raise SystemCallError.new("Cannot publish the add-on", errno)
    rescue Fiddle::DLError
      raise Invalid, "Plugin installation requires a filesystem with an atomic no-replace rename."
    end
  end
end
