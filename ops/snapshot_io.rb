require "openssl"
require "securerandom"
require "sqlite3"
require "tmpdir"
require "rubygems/package"
require "json"
require "digest"

# Shared authenticated archive format. Each deployment supplies a distinct
# header, manifest policy and any extra credential revocations.
class SnapshotIO
  NONCE = 12
  TAG = 16

  def initialize(instance)
    @instance = instance
    @instance.check_directory!
    @key = [instance.secret("backup", 32)].pack("H*")
    @fingerprint = Digest::SHA256.hexdigest(instance.secret("rails", 64))
  end

  def create
    @instance.check_directory!
    raise "Missing board database." unless @instance.database.file?
    destination = @instance.dir.join("backups", "#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}-#{SecureRandom.hex(5)}.rbs")
    Dir.mktmpdir("snapshot-", @instance.dir.to_s) do |tmp|
      db = File.join(tmp, "board.sqlite3")
      copy_database(db)
      archive = File.join(tmp, "snapshot.tar")
      File.open(archive, "wb", 0o600) do |io|
        Gem::Package::TarWriter.new(io) do |tar|
          add_file(tar, "board.sqlite3", db)
          @instance.dir.join("files").find do |path|
            raise "Cannot snapshot links or special files." if path.symlink? || !(path.directory? || (path.file? && path.stat.nlink == 1))
            next if path.directory?
            name = path.relative_path_from(@instance.dir).to_s
            raise "Unsupported storage path." unless storage_path?(name)
            add_file(tar, name, path)
          end
          metadata = JSON.generate(policy.merge(
            created_at: Time.now.utc.to_s, schema: versions(db),
            gem_lock: Digest::SHA256.file(@instance.class::ROOT.join("Gemfile.lock")).hexdigest))
          tar.add_file_simple("settings.json", 0o600, metadata.bytesize) { |out| out.write(metadata) }
        end
      end
      encrypted = File.join(tmp, "encrypted")
      encrypt(archive, encrypted)
      File.link(encrypted, destination)
      File.open(destination.dirname, "r", &:fsync)
    end
    destination
  end

  def restore(snapshot, target)
    raise "Use the same deployment type." unless target.instance_of?(@instance.class)
    raise "Choose a new, empty location." if target.dir.exist? || target.dir.symlink?
    raise "Choose a regular snapshot file." unless File.file?(snapshot) && !File.symlink?(snapshot)
    Dir.mktmpdir("restore-", @instance.dir.to_s) do |tmp|
      archive = File.join(tmp, "verified.tar")
      decrypt(snapshot, archive)
      target.prepare_directory!(recover_from: @instance) do |candidate|
        extract_verified_archive(archive, candidate)
        revoke_credentials(candidate.database)
      end
    end
  end

  private

  def extract_verified_archive(archive, target)
    File.open(archive, "rb") do |io|
      Gem::Package::TarReader.new(io) do |tar|
        tar.each do |entry|
          name = entry.full_name
          raise "Invalid snapshot entry." unless entry.file? && (%w[board.sqlite3 settings.json].include?(name) || storage_path?(name))
          file = name == "board.sqlite3" ? target.database : target.dir.join(name)
          file.dirname.mkpath
          File.open(file, "wbx", 0o600) { |out| IO.copy_stream(entry, out) }
        end
      end
    end
    settings = JSON.parse(target.dir.join("settings.json").read)
    raise "Incompatible snapshot." unless policy.all? { |key, value| settings[key] == value } &&
      target.database.file? && settings["schema"] == versions(target.database) &&
      settings["gem_lock"] == Digest::SHA256.file(@instance.class::ROOT.join("Gemfile.lock")).hexdigest
  end

  def revoke_credentials(path)
    SQLite3::Database.open(path.to_s) do |db|
      validate!(db)
      db.execute("PRAGMA foreign_keys = ON")
      db.transaction do
        db.execute("DELETE FROM sessions")
        db.execute("DELETE FROM invitations")
        db.execute("DELETE FROM invitation_codes") if db.table_info("invitation_codes").any?
        db.execute("UPDATE members SET reset_nonce = NULL, pending_challenge_digest = NULL, otp_recovery_digests = '[]'")
        if db.table_info("members").any? { |column| column["name"] == "password_recovery_digests" }
          db.execute("UPDATE members SET password_recovery_digests = '[]'")
        end
        # A claim pending in the snapshot may since have been used or cancelled.
        if db.table_info("archive_identities").any? { |column| column["name"] == "claim_digest" }
          db.execute(<<~SQL)
            UPDATE archive_identities SET claim_digest = NULL, claim_expires_at = NULL
            WHERE claim_digest IS NOT NULL OR claim_expires_at IS NOT NULL
          SQL
        end
        # A later hold or closure cannot be inferred from this old copy.
        # Recheck access offline and invalidate even unconsumed trials.
        %w[imported_mail_files draft_files].each do |table|
          file_columns = db.table_info(table).map { |column| column["name"] }
          next unless file_columns.include?("released_at")
          db.execute("UPDATE #{table} SET released_at = NULL")
          if file_columns.include?("review_generation")
            db.execute("UPDATE #{table} SET review_generation = ?", [SecureRandom.hex(16)])
          end
        end
        after_revoke(db)
      end
      validate!(db)
      checkpoint = db.get_first_row("PRAGMA wal_checkpoint(TRUNCATE)")
      raise "Could not checkpoint the restored database." unless checkpoint.first.zero?
    end
  end

  def after_revoke(_db)
  end

  def storage_path?(name)
    name.match?(%r{\Afiles/(?:[A-Za-z0-9_-][A-Za-z0-9._-]*/)*[A-Za-z0-9_-][A-Za-z0-9._-]*\z})
  end

  def add_file(tar, name, path)
    File.open(path, "rb") do |input|
      stat = input.stat
      tar.add_file_simple(name, 0o600, stat.size) { |out| IO.copy_stream(input, out) }
      raise "File changed during backup." unless [stat.size, stat.mtime] == [input.stat.size, input.stat.mtime]
    end
  end

  def versions(path)
    SQLite3::Database.open(path.to_s, readonly: true) { |db| db.execute("SELECT version FROM schema_migrations ORDER BY version").flatten }
  end

  def copy_database(path)
    SQLite3::Database.open(@instance.database.to_s, readonly: true) do |source|
      SQLite3::Database.open(path) do |copy|
        backup = SQLite3::Backup.new(copy, "main", source, "main")
        begin
          raise "SQLite backup incomplete." unless backup.step(-1) == SQLite3::Constants::ErrorCode::DONE
        ensure
          backup.finish
        end
        validate!(copy)
      end
    end
  end

  def validate!(db)
    raise "SQLite checks failed." unless db.get_first_value("PRAGMA integrity_check") == "ok" &&
      db.execute("PRAGMA foreign_key_check").empty?
  end

  # Authenticate the format and the Rails key required by encrypted columns.
  def cipher(direction, nonce, tag = nil)
    c = OpenSSL::Cipher.new("aes-256-gcm")
    direction == :encrypt ? c.encrypt : c.decrypt
    c.key = @key
    c.iv = nonce
    c.auth_tag = tag if tag
    c.auth_data = self.class::MAGIC + @fingerprint
    c
  end

  def transfer(c, input, output, bytes)
    while bytes.positive?
      chunk = input.read([65_536, bytes].min)
      raise "Truncated snapshot." unless chunk
      output.write(c.update(chunk))
      bytes -= chunk.bytesize
    end
    output.write(c.final)
  end

  def encrypt(source, destination)
    nonce = SecureRandom.random_bytes(NONCE)
    c = cipher(:encrypt, nonce)
    File.open(destination, "wbx", 0o600) do |out|
      out.write(self.class::MAGIC + nonce)
      File.open(source, "rb") { |input| transfer(c, input, out, input.size) }
      out.write(c.auth_tag(TAG))
      out.fsync
    end
  end

  def decrypt(source, destination)
    File.open(source, "rb") do |input|
      bytes = input.size - self.class::MAGIC.bytesize - NONCE - TAG
      raise "Invalid snapshot header." unless bytes.positive? && input.read(self.class::MAGIC.bytesize) == self.class::MAGIC
      nonce = input.read(NONCE)
      tag = input.pread(TAG, input.size - TAG)
      raise "Invalid authentication tag." unless tag.bytesize == TAG
      c = cipher(:decrypt, nonce, tag)
      File.open(destination, "wbx", 0o600) { |out| transfer(c, input, out, bytes) }
    end
  rescue OpenSSL::Cipher::CipherError
    raise "Snapshot authentication failed. Check both recovery keys and the file."
  end
end
