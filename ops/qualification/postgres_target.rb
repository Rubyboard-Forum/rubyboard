require_relative "../board/postgres"

module Qualification
  class PostgresTarget
    attr_reader :name

    def initialize(url)
      Board::Postgres.validate_url!(url)
      uri = URI.parse(url)
      @name = uri.path.to_s.delete_prefix("/")
      params = URI.decode_www_form(uri.query.to_s)
      host = params.assoc("host")&.last
      port = params.assoc("port")&.last || "5432"
      keys = params.map(&:first).sort
      unless uri.host.to_s.empty? && uri.port.nil? && uri.password.nil? && uri.fragment.nil? &&
          uri.user&.match?(/\A[a-z][a-z0-9_]{0,62}\z/) && name.match?(/\Arbload_[a-z0-9_]+_test\z/) &&
          (keys == ["host"] || keys == %w[host port]) &&
          host&.start_with?("/") && !host.match?(/[[:cntrl:],]/) &&
          port.match?(/\A\d{1,5}\z/) && (1..65_535).cover?(port.to_i) &&
          File.socket?(File.join(host, ".s.PGSQL.#{port}"))
        raise ArgumentError, "Choose an explicit login and a local Unix socket for a fresh rbload_*_test database."
      end

      @connection = Board::Postgres.new(url)
    rescue URI::InvalidURIError
      raise ArgumentError, "Provide one local PostgreSQL connection URI."
    end

    def check!
      @connection.with_empty_database do |database|
        unless database.server_version / 10_000 == 18
          raise "Use PostgreSQL 18 for this qualification."
        end

        private_owner = database.exec(<<~SQL).getvalue(0, 0) == "t"
          SELECT inet_client_addr() IS NULL AND session_user = current_user AND current_schema() = 'public'
            AND databases.datdba = users.oid AND NOT users.rolsuper
            AND NOT EXISTS (
              SELECT 1 FROM aclexplode(COALESCE(databases.datacl, acldefault('d', databases.datdba))) AS access
              WHERE access.grantee <> databases.datdba AND access.privilege_type = 'CONNECT'
            )
          FROM pg_database AS databases JOIN pg_roles AS users ON users.rolname = current_user
          WHERE databases.datname = current_database()
        SQL
        raise "Use a private database owned by the non-superuser login. Revoke CONNECT from PUBLIC and other roles." unless private_owner
      end
    end
  end
end
