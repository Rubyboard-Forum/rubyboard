require "etc"
require "open3"
require "pg"
require "uri"

module Board
  class Postgres
    CONNECTION_OPTIONS = %w[host port dbname user password sslmode sslrootcert sslcert sslkey connect_timeout].freeze
    EMPTY_DATABASE = <<~SQL.freeze
      NOT EXISTS (SELECT 1 FROM pg_namespace WHERE nspname NOT LIKE 'pg_%' AND nspname NOT IN ('public', 'information_schema'))
      AND NOT EXISTS (SELECT 1 FROM pg_depend WHERE refclassid = 'pg_namespace'::regclass AND refobjid = 'public'::regnamespace)
      AND NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname <> 'plpgsql')
    SQL
    INSTALL_LOCK = 184_823_421
    NO_PASSWORD_FILE = "/dev/null/rubyboard-pgpass"

    def self.validate_url!(url)
      unless url.is_a?(String) && url.start_with?("postgresql://", "postgres://") && url.bytesize <= 8192 && !url.match?(/[[:cntrl:]]/)
        raise ArgumentError, "Set RUBYBOARD_DATABASE_URL to a PostgreSQL URI for a dedicated database."
      end
    end

    def self.clear_overrides!
      ENV.keys.grep(/\APG[A-Z_]+\z/).each { |name| ENV.delete(name) }
      ENV["PGPASSFILE"] = NO_PASSWORD_FILE
    end

    def initialize(url)
      self.class.validate_url!(url)
      options = PG::Connection.conninfo_parse(url).select { |option| option[:val] }
      unless options.all? { |option| CONNECTION_OPTIONS.include?(option[:keyword]) && !option[:val].match?(/[[:cntrl:]]/) }
        raise ArgumentError, "The PostgreSQL URI contains unsupported connection options."
      end
      @settings = options.to_h { |option| [option[:keyword], option[:val]] }
      @database = @settings.fetch("dbname", "")
      uri = URI.parse(url)
      unless @database.match?(/\A[A-Za-z0-9_][A-Za-z0-9_-]{0,62}\z/) && !@settings.fetch("host", "").include?(",") &&
          uri.fragment.nil? && URI::DEFAULT_PARSER.unescape(uri.path.to_s) == "/#{@database}"
        raise ArgumentError, "Use one PostgreSQL server and name its dedicated database in the URI."
      end
      # A Unix socket or local proxy is already on this host. For a remote
      # service both Rails and pg_dump must check the same server identity.
      host = @settings.fetch("host", "")
      unless host.empty? || host.start_with?("/") || %w[localhost 127.0.0.1 ::1].include?(host)
        @settings["sslmode"] ||= "verify-full"
        unless @settings["sslmode"] == "verify-full"
          raise ArgumentError, "Remote PostgreSQL needs sslmode=verify-full and a trusted root certificate."
        end
      end
      @settings["user"] ||= Etc.getpwuid.name
      @settings["connect_timeout"] ||= "5"
      @settings["passfile"] = NO_PASSWORD_FILE
      @local_environment = { "PATH" => ENV.fetch("PATH"), "LC_ALL" => "C" }
      @tool_environment = @local_environment.merge(options.to_h { |option| [option[:envvar], option[:val]] }).merge(
        "PGUSER" => @settings.fetch("user"), "PGCONNECT_TIMEOUT" => @settings.fetch("connect_timeout"), "PGPASSFILE" => NO_PASSWORD_FILE)
      @tool_environment["PGSSLMODE"] = @settings["sslmode"] if @settings.key?("sslmode")
    rescue PG::Error, URI::InvalidURIError
      raise ArgumentError, "Use a valid PostgreSQL URI in RUBYBOARD_DATABASE_URL."
    end

    def connect
      self.class.clear_overrides!
      PG.connect(@settings) do |database|
        raise "Use PostgreSQL 15 or newer." if database.server_version < 150_000
        if database.exec("SHOW is_superuser").getvalue(0, 0) != "off"
          raise "Use a dedicated PostgreSQL login without superuser privileges."
        end
        yield database
      end
    rescue PG::Error
      raise "PostgreSQL operation failed. Check the database, login, TLS and schema permissions."
    end

    def rails_url
      parameters = @settings.except("dbname", "passfile").sort.map do |key, value|
        "#{key}=#{URI::DEFAULT_PARSER.escape(value, /[^a-zA-Z0-9._~-]/)}"
      end
      "postgresql:///#{@database}?#{parameters.join('&')}"
    end

    def preflight!
      connect do |database|
        check_empty!(database)
        check_tools!(database.server_version / 10_000)
      end
    end

    def with_empty_database
      connect do |database|
        lock = database.exec_params("SELECT pg_try_advisory_lock($1::bigint)", [INSTALL_LOCK]).getvalue(0, 0)
        raise "PostgreSQL is busy with another RubyBoard install or restore." unless lock == "t"
        check_empty!(database)
        yield database
      end
    end

    def register!(identity)
      connect do |database|
        database.transaction do |db|
          db.exec("CREATE TABLE public.rubyboard_installation (identity text PRIMARY KEY NOT NULL)")
          db.exec_params("INSERT INTO public.rubyboard_installation (identity) VALUES ($1)", [identity])
        end
      end
    end

    def versions(identity)
      connect do |database|
        check_identity!(database, identity)
        database.exec("SELECT version FROM public.schema_migrations ORDER BY version").column_values(0)
      end
    end

    def pending_move?(identity)
      connect do |database|
        check_identity!(database, identity)
        database.exec("SELECT 1 FROM public.move_checkpoints LIMIT 1").ntuples.positive?
      end
    end

    def dump!(path, identity)
      connect do |database|
        check_identity!(database, identity)
        check_tools!(database.server_version / 10_000)
        run_tool!("pg_dump", "--format=custom", "--schema=public", "--no-owner", "--no-acl", "--no-password",
          "--file", path.to_s)
        database.server_version / 10_000
      end
    end

    def restore!(path, before:, after:, major:)
      with_empty_database do |database|
        server_major = database.server_version / 10_000
        raise "Use the same or a newer PostgreSQL server major version than the snapshot." if server_major < major
        check_tools!(server_major)
        script = path.dirname.join("restore.sql")
        list = restore_list(path)
        run_tool!("pg_restore", "--no-owner", "--no-acl", "--no-tablespaces", "--no-comments", "--exit-on-error",
          "--use-list", list.to_s, "--file", script.to_s, path.to_s, connected: false)
        adapt_restore_header(script, server_major)
        run_tool!("psql", "--no-psqlrc", "--no-password", "--single-transaction", "--set", "ON_ERROR_STOP=1",
          "--file", before.to_s, "--file", script.to_s, "--file", after.to_s)
      end
    end

    def self.require_empty_sql
      <<~SQL
        DO $rubyboard$
        BEGIN
          IF NOT (#{EMPTY_DATABASE}) THEN
            RAISE EXCEPTION 'Choose a dedicated empty PostgreSQL database';
          END IF;
        END
        $rubyboard$;
      SQL
    end

    private

    def check_empty!(database)
      empty = database.exec("SELECT #{EMPTY_DATABASE}").getvalue(0, 0) == "t"
      raise "Choose a dedicated empty PostgreSQL database. Existing database objects were found." unless empty
      permitted = database.exec(<<~SQL).getvalue(0, 0)
        SELECT has_schema_privilege('public', 'USAGE') AND has_schema_privilege('public', 'CREATE')
          AND current_setting('transaction_read_only') = 'off' AND current_schema() = 'public'
      SQL
      raise "Use a writable PostgreSQL login with USAGE and CREATE on the public schema." unless permitted == "t"
    end

    def check_identity!(database, identity)
      unless database.exec("SELECT to_regclass('public.rubyboard_installation') IS NOT NULL").getvalue(0, 0) == "t" &&
          database.exec("SELECT identity FROM public.rubyboard_installation").column_values(0) == [identity]
        raise "The PostgreSQL database does not belong to this RubyBoard data directory."
      end
    end

    def check_tools!(server_major)
      versions = %w[pg_dump pg_restore psql].map do |tool|
        output, status = Open3.capture2(@local_environment, tool, "--version", unsetenv_others: true, err: File::NULL)
        major = output[/\(PostgreSQL\) (\d+)/, 1]
        raise "Install the PostgreSQL client tools (pg_dump, pg_restore and psql)." unless status.success? && major
        major.to_i
      end
      unless versions.uniq.size == 1 && versions.first >= server_major
        raise "Use PostgreSQL client tools from one major version at least as new as the server."
      end
    rescue Errno::ENOENT
      raise "Install the PostgreSQL client tools (pg_dump, pg_restore and psql)."
    end

    # Newer pg_restore writes this setting even for a dump from PostgreSQL 16.
    # Stop at the end of the session settings. A post can contain the same line.
    def adapt_restore_header(script, server_major)
      return if server_major >= 17

      File.open(script, "r+b") do |sql|
        while (line = sql.gets(1024))
          next if line.strip.empty? || line.start_with?("--", "\\restrict ")
          break unless line.start_with?("SET ")
          next unless line.chomp == "SET transaction_timeout = 0;"

          sql.seek(-line.bytesize, IO::SEEK_CUR)
          sql.write("-- ")
          break
        end
      end
    end

    def restore_list(path)
      output, status = Open3.capture2(@local_environment, "pg_restore", "--list", path.to_s,
        unsetenv_others: true, err: File::NULL)
      raise "Could not read the PostgreSQL dump." unless status.success?
      list = path.dirname.join("restore.list")
      # The target database already has its own public schema.
      list.write(output.lines.reject { |line| line.match?(/\A\d+; \d+ \d+ SCHEMA - public /) }.join)
      list
    end

    def run_tool!(tool, *arguments, connected: true)
      environment = connected ? @tool_environment : @local_environment
      success = system(environment, tool, *arguments, unsetenv_others: true,
        in: File::NULL, out: File::NULL, err: File::NULL)
      raise "#{tool} failed. Check the PostgreSQL client tools, permissions and destination space." unless success
    end
  end
end
