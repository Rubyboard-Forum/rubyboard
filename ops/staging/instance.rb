require "openssl"
require "pathname"
require "securerandom"
require_relative "../board/installation_directory"

module Staging
  class Instance
    include Board::InstallationDirectory

    ROOT = Pathname.new(__dir__).join("../..").realpath
    attr_reader :dir, :port

    def initialize(path = ENV.fetch("RUBYBOARD_STAGE_DIR", ROOT.join("storage/staging")))
      @dir = Pathname.new(path).expand_path
      @port = Integer(ENV.fetch("RUBYBOARD_STAGE_PORT", "3443"), 10)
      raise ArgumentError, "Choose an unprivileged port." unless (1024..65535).cover?(port)
    end

    def origin = "https://127.0.0.1:#{port}"
    def database = dir.join("board.sqlite3")
    def key(name) = dir.join("keys", name)
    def certificate = dir.join("certificate.pem")
    def mailbox = dir.join("mail")

    def check_directory!
      check_location!
      raise "Stage directory must be private and owned by this user." unless dir.directory? &&
        dir.stat.owned? && (dir.stat.mode & 0o077).zero?
      secret("gate", 24)
      %w[board.sqlite3 board.sqlite3-shm board.sqlite3-wal board.sqlite3-journal].each do |name|
        file = dir.join(name)
        next unless file.exist? || file.symlink?
        raise "Unsafe staging database path." unless file.file? && !file.symlink? && file.stat.owned? && file.stat.nlink == 1
      end
    end

    def secret(name, bytes)
      file = key(name)
      raise "Insecure key permissions." unless file.file? && !file.symlink? && file.stat.nlink == 1 &&
        file.stat.owned? && (file.stat.mode & 0o077).zero?
      value = file.read.strip
      raise "Invalid #{name} key." unless value.match?(/\A[0-9a-f]{#{bytes * 2}}\z/)
      value
    end

    def provision!(recover_from: nil)
      check_location!
      FileUtils.mkdir_p(dir.parent, mode: 0o700)
      dir.mkdir(0o700) # Never overwrite an existing installation.
      %w[keys mail backups files].each { |name| dir.join(name).mkdir(0o700) }
      write_private(key("rails"), recover_from ? recover_from.secret("rails", 64) : SecureRandom.hex(64))
      write_private(key("backup"), SecureRandom.hex(32))
      write_private(key("gate"), SecureRandom.hex(24))
      issue_certificate!
      check_directory!
    end

    def self.check_environment!
      if ENV.values_at("DATABASE_URL", "PRIMARY_DATABASE_URL", "RUBYBOARD_DATABASE_URL").any?
        raise "Refusing an external database override."
      end
      raise "Staging uses an isolated SQLite database." unless ENV.fetch("RUBYBOARD_DATABASE", "sqlite") == "sqlite"
    end

    def activate!
      self.class.check_environment!
      check_directory!
      ENV["RAILS_ENV"] = ENV["RACK_ENV"] = "staging"
      ENV["RUBYBOARD_STAGE_DIR"] = dir.to_s
      ENV["RUBYBOARD_DATABASE"] = "sqlite"
      ENV["RUBYBOARD_REGISTRATION"] = "invite"
      ENV["RUBYBOARD_MAIL_FROM"] = "RubyBoard <board@example.test>"
      ENV.delete("SECRET_KEY_BASE_DUMMY")
      ENV["SECRET_KEY_BASE"] = secret("rails", 64)
      File.umask(0o077)
    end

    private

    def check_location!
      if dir == ROOT || (dir.to_s.start_with?("#{ROOT}/") && !dir.to_s.start_with?("#{ROOT}/storage/"))
        raise "Use storage/ or a private directory outside the source tree."
      end
      raise "Use a real path without symlinks." if dir.ascend.any?(&:symlink?)
      if dir.parent.ascend.any? { |folder| folder.join("keys/rails").file? }
        raise "Choose a directory outside any existing board."
      end
    end

    def write_private(path, data)
      File.open(path, "wx", 0o600) { |f| f.puts(data) }
    end

    def issue_certificate!
      tls = OpenSSL::PKey::RSA.new(2048)
      cert = OpenSSL::X509::Certificate.new
      cert.version = 2
      cert.serial = SecureRandom.random_number(2**127) + 1
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=RubyBoard private rehearsal")
      cert.public_key = tls.public_key
      cert.not_before = Time.now - 60
      cert.not_after = Time.now + 90 * 86_400
      extensions = OpenSSL::X509::ExtensionFactory.new
      extensions.subject_certificate = extensions.issuer_certificate = cert
      cert.add_extension(extensions.create_extension("basicConstraints", "CA:FALSE", true))
      cert.add_extension(extensions.create_extension("keyUsage", "digitalSignature,keyEncipherment", true))
      cert.add_extension(extensions.create_extension("extendedKeyUsage", "serverAuth"))
      cert.add_extension(extensions.create_extension("subjectAltName", "IP:127.0.0.1"))
      cert.sign(tls, OpenSSL::Digest::SHA256.new)
      write_private(key("tls.pem"), tls.to_pem)
      write_private(certificate, cert.to_pem)
    end
  end
end
