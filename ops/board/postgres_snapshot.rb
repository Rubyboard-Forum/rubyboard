require_relative "instance"
require_relative "../snapshot_io"
require "time"

module Board
  class PostgresSnapshot < SnapshotIO
    MAGIC = "RubyBoard PostgreSQL production v1\n".b.freeze
    BACKEND = "postgresql"
    REVOKE = <<~SQL.freeze
      DELETE FROM public.sessions;
      DELETE FROM public.invitations;
      DO $$
      BEGIN
        IF to_regclass('public.invitation_codes') IS NOT NULL THEN
          DELETE FROM public.invitation_codes;
        END IF;
      END $$;
      DELETE FROM public.owner_setups;
      UPDATE public.members SET reset_nonce = NULL, pending_challenge_digest = NULL,
        otp_recovery_digests = '[]', password_recovery_digests = '[]';
      UPDATE public.archive_identities SET claim_digest = NULL, claim_expires_at = NULL
        WHERE claim_digest IS NOT NULL OR claim_expires_at IS NOT NULL;
      UPDATE public.imported_mail_files SET released_at = NULL,
        review_generation = replace(gen_random_uuid()::text, '-', '');
      UPDATE public.draft_files SET released_at = NULL,
        review_generation = replace(gen_random_uuid()::text, '-', '');
      UPDATE public.registration_settings SET mode = 'closed';
      UPDATE public.board_settings SET public_indexing = FALSE;
      UPDATE public.alert_mails SET frequency = 'off', nonce = replace(gen_random_uuid()::text, '-', ''),
        due_at = NULL, failures = 0, batch_end = NULL, lease = NULL,
        through_id = COALESCE((SELECT MAX(id) FROM public.alerts WHERE member_id = alert_mails.member_id), 0);
    SQL

    def initialize(instance)
      raise "Expected a PostgreSQL production installation." unless instance.is_a?(Instance) && instance.postgresql?
      super
    end

    def create
      @instance.check_directory!
      destination = @instance.dir.join("backups", "#{Time.now.utc.strftime('%Y%m%dT%H%M%SZ')}-#{SecureRandom.hex(5)}.rbs")
      Dir.mktmpdir("snapshot-", @instance.dir.to_s) do |directory|
        workspace = Pathname.new(directory)
        dump = workspace.join("database.dump")
        schema = @instance.postgres.versions(@instance.database_identity)
        major = @instance.postgres.dump!(dump, @instance.database_identity)
        archive = workspace.join("snapshot.tar")
        File.open(archive, "wbx", 0o600) do |io|
          Gem::Package::TarWriter.new(io) do |tar|
            add_file(tar, "database.dump", dump)
            add_media(tar)
            settings = JSON.generate(backend: BACKEND, environment: "production", schema: schema,
              postgresql_major: major, gem_lock: gem_lock, created_at: Time.now.utc.iso8601)
            tar.add_file_simple("settings.json", 0o600, settings.bytesize) { |out| out.write(settings) }
          end
        end
        encrypted = workspace.join("encrypted")
        encrypt(archive, encrypted)
        File.link(encrypted, destination)
        File.open(destination.dirname, "r", &:fsync)
      end
      destination
    end

    def restore(snapshot, target)
      raise "Use the same database backend when restoring." unless target.is_a?(Instance) && target.postgresql?
      target.check_unused_directory!
      raise "Choose a regular snapshot file." unless File.file?(snapshot) && !File.symlink?(snapshot)
      Dir.mktmpdir("restore-", @instance.dir.to_s) do |directory|
        workspace = Pathname.new(directory)
        archive = workspace.join("verified.tar")
        decrypt(snapshot, archive)
        target.prepare_directory!(recover_from: @instance) do |candidate|
          settings = extract_archive(archive, workspace, candidate)
          before = workspace.join("check.sql")
          before.write(Postgres.require_empty_sql)
          after = workspace.join("revoke.sql")
          after.write(restore_checks(settings.fetch("schema"), candidate.database_identity) + REVOKE)
          candidate.postgres.restore!(workspace.join("database.dump"), before: before, after: after,
            major: settings.fetch("postgresql_major"))
        end
      end
    end

    private

    def gem_lock = Digest::SHA256.file(Instance::ROOT.join("Gemfile.lock")).hexdigest

    def add_media(tar)
      @instance.dir.join("files").find do |path|
        raise "Cannot snapshot links or special files." if path.symlink? || !(path.directory? || (path.file? && path.stat.nlink == 1))
        next if path.directory?
        name = path.relative_path_from(@instance.dir).to_s
        raise "Unsupported storage path." unless storage_path?(name)
        add_file(tar, name, path)
      end
    end

    def extract_archive(archive, workspace, candidate)
      File.open(archive, "rb") do |input|
        Gem::Package::TarReader.new(input) do |tar|
          tar.each do |entry|
            name = entry.full_name
            raise "Invalid snapshot entry." unless entry.file? && (%w[database.dump settings.json].include?(name) || storage_path?(name))
            target = storage_path?(name) ? candidate.dir.join(name) : workspace.join(name)
            target.dirname.mkpath
            File.open(target, "wbx", 0o600) { |output| IO.copy_stream(entry, output) }
          end
        end
      end
      settings = JSON.parse(workspace.join("settings.json").read)
      schema = settings["schema"]
      shipped = Instance::ROOT.glob("db/migrate/*.rb").map { |file| file.basename.to_s.split("_").first }.sort
      unless settings["environment"] == "production" && settings["backend"] == BACKEND && settings["gem_lock"] == gem_lock &&
          schema.is_a?(Array) && schema.any? && schema == shipped.take(schema.length) &&
          settings["postgresql_major"].is_a?(Integer) && settings["postgresql_major"].positive? && workspace.join("database.dump").file?
        raise "Incompatible PostgreSQL snapshot. Use the matching release and keys."
      end
      settings
    rescue JSON::ParserError
      raise "Invalid PostgreSQL snapshot metadata."
    end

    def restore_checks(versions, identity)
      expected = versions.map { |version| "'#{version}'" }.join(", ")
      <<~SQL
        DO $rubyboard$
        BEGIN
          IF (SELECT array_agg(identity ORDER BY identity) FROM public.rubyboard_installation)
            IS DISTINCT FROM ARRAY['#{identity}']::text[] OR
            (SELECT array_agg(version::text ORDER BY version) FROM public.schema_migrations)
            IS DISTINCT FROM ARRAY[#{expected}]::text[] THEN
            RAISE EXCEPTION 'The snapshot identity or schema did not match';
          END IF;
        END
        $rubyboard$;
      SQL
    end
  end
end
