module BoardTransfer
  # The stand-alone bridge only connects over a local Unix socket. Identifiers
  # come from adapter constants and a validated prefix. Text is sent as hex.
  class Database
    def initialize(connection, prefix)
      raise Invalid, "Invalid table prefix" unless /\A[a-zA-Z0-9_]{0,40}\z/.match?(prefix)
      @db, @prefix = connection, prefix
      query("SET SESSION sql_mode = 'STRICT_ALL_TABLES,NO_ENGINE_SUBSTITUTION'")
      query("SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ")
    end

    def identity = [@db.connection_options.values_at(:socket, :database), @prefix]

    def snapshot(write: false, commit: false)
      query(write ? "START TRANSACTION" : "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY")
      begin
        result = yield
        query(write && commit ? "COMMIT" : "ROLLBACK")
        result
      rescue StandardError
        query("ROLLBACK")
        raise
      end
    end

    def table_names
      @table_names ||= query("SELECT table_name FROM information_schema.tables WHERE table_schema=DATABASE() AND table_type='BASE TABLE' ORDER BY table_name").rows.filter_map do |(name)|
        next unless name.start_with?(@prefix)
        short = name.delete_prefix(@prefix)
        raise Invalid, "Unsupported identifier in board table list" unless /\A[a-zA-Z0-9_]+\z/.match?(short)
        short
      end
    end

    def require_transactional!(tables)
      tables.each do |table|
        engine = query("SELECT engine FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name=#{literal(@prefix + table)}").rows.dig(0, 0)
        raise Invalid, "Need InnoDB for #{table} on the offline copy" unless engine == "InnoDB"
      end
    end

    def query(sql)
      @db.query(sql.gsub("{prefix}", @prefix))
    end

    def insert(table, fields)
      columns = fields.keys.map { |key| column(key) }.join(",")
      values = fields.values.map { |value| literal(value) }.join(",")
      query("INSERT INTO {prefix}#{table} (#{columns}) VALUES (#{values})").last_insert_id
    end

    def update(table, key, id, fields)
      changes = fields.map { |name, value| "#{column(name)}=#{literal(value)}" }.join(",")
      query("UPDATE {prefix}#{table} SET #{changes} WHERE #{column(key)}=#{Integer(id)}")
    end

    private

    def column(name) = "`#{name}`"

    def literal(value)
      case value
      when Integer then value.to_s
      when String then "CONVERT(X'#{value.unpack1('H*')}' USING utf8mb4)"
      else raise Invalid, "Expected integer or text"
      end
    end
  end
end
