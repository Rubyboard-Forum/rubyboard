require "pathname"
require_relative "installation_directory"
require "digest"

module Board
  class Instance
    include InstallationDirectory

    ROOT = Pathname.new(__dir__).join("../..").realpath
    attr_reader :dir
    HOSTNAME = /\A(?=.{1,253}\z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z/
    BACKENDS = %w[postgresql sqlite].freeze
    DEFAULT_BACKEND = "postgresql"

    def self.default_data = File.join(Dir.home, ".local", "share", "rubyboard", "board")

    def self.validate_environment!
      abort "Use the registration controls in Administration." if ENV["RUBYBOARD_REGISTRATION"]
      host = ENV["RUBYBOARD_HOST"].to_s
      abort "Set RUBYBOARD_HOST to a lowercase DNS hostname without protocol or port." unless HOSTNAME.match?(host)
      %w[RUBYBOARD_MAIL_LIMIT RUBYBOARD_MEDIA_MIB].each do |key|
        abort "#{key} must be a nonnegative integer." unless ENV.fetch(key, "0").match?(/\A[0-9]{1,9}\z/)
      end
      host
    end

    def initialize(path = ENV.fetch("RUBYBOARD_DATA"), backend: nil, database_url: nil)
      @dir = Pathname.new(path)
      raise ArgumentError, "Choose an absolute data directory." unless dir.absolute?
      @dir = dir.cleanpath
      raise ArgumentError, "Choose PostgreSQL or SQLite as the database backend." if backend && !BACKENDS.include?(backend)
      @requested_backend = backend
      @database_url = database_url
    end

    def database = dir.join("board.sqlite3")
    def key(name) = dir.join("keys", name)

    def backend
      stored = read_setting(dir.join("database"), "database selector", 16)
      raise "Invalid board database selector." if stored && !BACKENDS.include?(stored)
      sqlite_file = database.exist? || database.symlink?
      credential = key("database-url")
      if (credential.exist? || credential.symlink?) && stored != "postgresql"
        raise "A private PostgreSQL credential requires the PostgreSQL database selector."
      end
      raise "Found SQLite data in a PostgreSQL installation." if stored == "postgresql" && sqlite_file
      stored ||= "sqlite" if sqlite_file
      if stored && @requested_backend && stored != @requested_backend
        raise "The selected backend differs from the installed backend. Use the existing database backend."
      end
      selected = stored || @requested_backend || "sqlite"
      raise "Unset RUBYBOARD_DATABASE_URL when using SQLite." if selected == "sqlite" && @database_url
      selected
    end

    def postgresql? = backend == "postgresql"

    def database_url
      stored = read_setting(key("database-url"), "database credential", 8193)
      if stored && @database_url && stored != @database_url
        raise "RUBYBOARD_DATABASE_URL differs from the private database settings."
      end
      stored || @database_url
    end

    def postgres
      require_relative "postgres"
      @postgres ||= Postgres.new(database_url)
    end

    def database_identity = Digest::SHA256.hexdigest(secret("rails", 64))

    def save_host!(host)
      raise ArgumentError, "Invalid board hostname." unless HOSTNAME.match?(host)
      write_setting(dir.join("host"), host)
    end

    def copy_mail_key_from(source)
      password = read_setting(source.key("smtp"), "SMTP credential", 8193)
      write_setting(key("smtp"), password) if password
    end

    def saved_host
      host = read_setting(dir.join("host"), "hostname", 254)
      raise "Invalid board hostname file." if host && !HOSTNAME.match?(host)
      host
    end

    def check_directory!
      check_location!
      private_directory!(dir)
      private_directory!(dir.join("keys"))
      raise "Use a production installation." if key("gate").exist? || dir.join("certificate.pem").exist?
      %w[files backups].each do |name|
        path = dir.join(name)
        private_directory!(path) if path.exist? || path.symlink?
      end
      %w[board.sqlite3 board.sqlite3-shm board.sqlite3-wal board.sqlite3-journal].each do |name|
        path = dir.join(name)
        next unless path.exist? || path.symlink?
        raise "Unsafe database path." unless path.file? && !path.symlink? && path.stat.owned? && path.stat.nlink == 1
      end
      backend
      self
    end

    def provision!(recover_from: nil)
      # Let Bundler select the locked version before the first key is generated.
      require "securerandom"
      check_location!
      selected = backend
      postgres if selected == "postgresql"
      rails = recover_from ? recover_from.secret("rails", 64) : SecureRandom.hex(64)
      FileUtils.mkdir_p(dir.parent, mode: 0o700)
      dir.mkdir(0o700)
      %w[keys backups files].each { |name| dir.join(name).mkdir(0o700) }
      { "rails" => rails, "backup" => SecureRandom.hex(32) }.each do |name, value|
        write_setting(key(name), value)
      end
      write_setting(dir.join("database"), selected)
      write_setting(key("database-url"), database_url) if selected == "postgresql"
      if recover_from && (host = recover_from.saved_host)
        save_host!(host)
      end
      check_directory!
    end

    def secret(name, bytes)
      raise "Unknown secret." unless %w[rails backup].include?(name)
      private_directory!(dir.join("keys"))
      file = key(name)
      raise "Unsafe key." unless file.file? && !file.symlink? && file.stat.nlink == 1 &&
        file.stat.owned? && (file.stat.mode & 0o077).zero?
      value = file.read.strip
      raise "Invalid #{name} key." unless value.match?(/\A[0-9a-f]{#{bytes * 2}}\z/)
      value
    end

    private

    def installation_candidate(path)
      self.class.new(path, backend: backend, database_url: database_url)
    end

    def write_setting(path, value)
      private_directory!(path.dirname)
      File.open(path, "wx", 0o600) do |out|
        out.puts(value)
        out.fsync
      end
    end

    def read_setting(path, label, maximum)
      return unless path.exist? || path.symlink?
      private_directory!(path.dirname)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |input|
        stat = input.stat
        unless stat.file? && stat.nlink == 1 && stat.owned? && (stat.mode & 0o077).zero? && stat.size <= maximum
          raise "Unsafe board #{label} file."
        end
        input.read(maximum + 1).to_s.delete_suffix("\n")
      end
    rescue Errno::ELOOP
      raise "Unsafe board #{label} file."
    end

    def check_location!
      if dir == ROOT || (dir.to_s.start_with?("#{ROOT}/") && !dir.to_s.start_with?("#{ROOT}/storage/")) ||
          dir == ROOT.join("storage/staging") || dir.to_s.start_with?("#{ROOT}/storage/staging/")
        raise "Use a private directory outside the project or a separate folder under storage/."
      end
      raise "Use a real path without symlinks." if dir.ascend.any?(&:symlink?)
      if dir.parent.ascend.any? { |folder| folder.join("keys/rails").file? }
        raise "Choose a directory outside any existing board."
      end
    end

    def private_directory!(path)
      raise "Expected a private directory owned by this user." unless path.directory? &&
        !path.symlink? && path.stat.owned? && (path.stat.mode & 0o077).zero?
    end
  end
end
