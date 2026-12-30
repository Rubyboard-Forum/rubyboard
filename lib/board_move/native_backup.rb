require "fileutils"
require "find"
require "rubygems/package"
require "tmpdir"

module BoardMove
  # The recovery archive is never accepted by the web importer or executed
  # as SQL. It is an offline copy of the complete, dedicated source database
  # and install tree, including data for which another engine has no schema.
  class NativeBackup
    FORMAT = "rubyboard-native-backup/1"

    def initialize(key)
      @key = Pathname.new(key)
      private_file!(@key)
      raise Invalid, "Use a separate, single-line random backup key" unless
        @key.size.between?(32, 513) && @key.binread.match?(/\A[!-~]{32,512}\n?\z/)
    end

    def create(path, root)
      destination = Pathname.new(path)
      private_dir!(destination.parent)
      tree = Pathname.new(root)
      raise Invalid, "Use a real installation directory" unless tree.absolute? && tree.directory? && tree.realpath == tree && !tree.root?
      raise Invalid, "Keep the archive and its key outside the source tree" if [destination, @key].any? { |file| file.ascend.include?(tree) }
      raise Invalid, "Choose an unused archive path" if destination.exist? || destination.symlink?
      Dir.mktmpdir("recovery-", destination.parent.to_s) do |tmp|
        work = Pathname.new(tmp)
        dump(work)
        write_archive(work, tree)
        crypt(work.join("backup.tar"), work.join("backup.gpg"), :encrypt)
        File.link(work.join("backup.gpg"), destination)
      end
    end

    def unpack(path, directory)
      source, dest = Pathname.new(path), Pathname.new(directory)
      private_file!(source)
      private_dir!(dest.parent)
      raise Invalid, "Choose a new private destination" unless dest.cleanpath == dest && !dest.exist? && !dest.symlink?
      Dir.mktmpdir("recover-", dest.parent.to_s) do |tmp|
        work = Pathname.new(tmp)
        crypt(source, work.join("backup.tar"), :decrypt)
        out = work.join("recovery")
        out.mkdir(0o700)
        read_archive(work.join("backup.tar"), out)
        raise Invalid, "Destination changed" if dest.exist? || dest.symlink?
        out.rename(dest)
      end
    end

    private

    def private_file!(path)
      raise Invalid, "Expected an absolute owner-only file" unless path.absolute? && path.realpath == path &&
        path.file? && path.stat.owned? && (path.stat.mode & 0o077).zero?
    end

    def private_dir!(path)
      raise Invalid, "Use a private 0700 directory outside the web root" unless path.absolute? && path.directory? &&
        path.realpath == path && path.stat.owned? && (path.stat.mode & 0o077).zero? &&
        !path.ascend.any? { |entry| entry.basename.to_s == "public" }
    end

    def dump(work)
      socket = ENV.fetch("DB_SOCKET")
      db = ENV.fetch("DB_NAME")
      raise Invalid, "Use an absolute local socket" unless socket.start_with?("/") && File.socket?(socket)
      raise Invalid, "Invalid database name" unless /\A[a-zA-Z0-9_][a-zA-Z0-9_-]*\z/.match?(db)
      config = work.join("client.cnf")
      config.write("[client]\n")
      if ENV["DB_PASSWORD_FILE"]
        password = Pathname.new(ENV["DB_PASSWORD_FILE"])
        private_file!(password)
        value = password.binread.chomp
        raise Invalid, "Use a single-line password file" if value.match?(/[\x00-\x1f]/)
        escaped = value.gsub(/[\\"]/) { |char| "\\#{char}" }
        config.open("ab") { |file| file.puts(%(password="#{escaped}")) }
      end
      ok = system("mariadb-dump", "--defaults-file=#{config}", "--protocol=socket", "--socket=#{socket}",
        "--user=#{ENV.fetch('DB_USER')}", "--single-transaction", "--quick", "--hex-blob", "--triggers",
        "--events", "--routines", "--no-tablespaces", "--skip-add-drop-table", "--skip-add-locks",
        "--", db, out: work.join("database.sql").to_s)
      raise Invalid, "Database backup failed. Check mariadb-dump and clone permissions" unless ok && work.join("database.sql").size.positive?
    end

    # GnuPG receives the key on a separate descriptor. Use a disposable home
    # so the invocation cannot save keys or modify the operator's keyring.
    def crypt(input, output, direction)
      Dir.mktmpdir("rbgpg-") do |home|
        mode = direction == :encrypt ? "--symmetric" : "--decrypt"
        @key.open("rb") do |key|
          ok = system("gpg", "--no-options", "--homedir", home, "--batch", "--quiet", "--no-symkey-cache",
            "--pinentry-mode", "loopback", "--passphrase-fd", "3", "--output", output.to_s, mode, input.to_s, 3 => key)
          raise Invalid, "GnuPG failed. Check the key, archive and local installation" unless ok
        end
      end
    end

    def write_archive(work, tree)
      records = []
      work.join("backup.tar").open("wb", 0o600) do |io|
        Gem::Package::TarWriter.new(io) do |tar|
          add_file(tar, records, work.join("database.sql"), "database.sql")
          Find.find(tree.to_s, ignore_error: false) do |filename|
            path = Pathname.new(filename)
            stat = path.lstat
            relative = path.relative_path_from(tree)
            next if relative.to_s == "."
            raise Invalid, "Only regular files and directories are supported" unless stat.file? || stat.directory?
            if stat.directory?
              records << { path: "site/#{relative}", directory: true }
            else
              add_file(tar, records, path, "site/#{relative}")
            end
          end
          index = JSON.generate(format: FORMAT, entries: records)
          tar.add_file_simple("manifest.json", 0o600, index.bytesize) { |out| out.write(index) }
        end
      end
    end

    # Numeric slots allow arbitrarily long paths without trusting tar names.
    def add_file(tar, records, path, name)
      slot = records.size.to_s
      hash = Digest::SHA256.new
      File.open(path, File::RDONLY | File::NOFOLLOW) do |file|
        raise Invalid, "Source file changed" unless file.stat.file?
        size = file.size
        tar.add_file_simple(slot, 0o600, size) do |out|
          while (chunk = file.read(128 * 1024))
            hash.update(chunk)
            out.write(chunk)
          end
          raise Invalid, "Source file changed" unless file.pos == size
        end
        records << { path: name, slot: slot, bytes: size, sha256: hash.hexdigest, executable: (file.stat.mode & 0o100).positive? }
      end
    end

    def read_archive(archive, out)
      (out / "site").mkdir(0o700)
      manifest = nil
      slots = {}
      archive.open("rb") do |io|
        Gem::Package::TarReader.new(io) do |tar|
          tar.each do |entry|
            raise Invalid, "Unexpected recovery entry" if manifest || !entry.file?
            name = entry.full_name
            if name == "manifest.json"
              manifest = JSON.parse(entry.read, max_nesting: 5, allow_duplicate_key: false)
              next
            end
            raise Invalid, "Invalid file number" unless /\A\d+\z/.match?(name) && !slots.key?(name)
            file = out.join(name)
            file.open("wbx", 0o600) { |copy| IO.copy_stream(entry, copy) }
            slots[name] = file
          end
        end
      end
      raise Invalid, "Missing recovery manifest" unless manifest && manifest["format"] == FORMAT
      manifest.fetch("entries").each do |row|
        name = row.fetch("path")
        raise Invalid, "Invalid recovery path" unless name == "database.sql" || (name.start_with?("site/") &&
          !name.split("/", -1).any? { |part| ["", ".", ".."].include?(part) })
        destination = out.join(name)
        raise Invalid, "Repeated recovery path" if destination.exist?
        if row["directory"]
          destination.mkdir(0o700)
          next
        end
        file = slots.delete(row["slot"])
        raise Invalid, "Damaged recovery file" unless file && file.size == row["bytes"] && Digest::SHA256.file(file).hexdigest == row["sha256"]
        file.chmod(0o700) if row["executable"]
        file.rename(destination)
      end
      raise Invalid, "Incomplete recovery archive" unless slots.empty? && out.join("database.sql").file?
    end
  end
end
