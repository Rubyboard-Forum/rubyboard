require "date"
require "json"
require "sqlite3"
require "time"
require "uri"

module Board
  # Copies a stopped, standalone SQLite snapshot into an already migrated,
  # empty PostgreSQL database. No application models or callbacks are invoked.
  class SqliteTransfer
    class Error < StandardError; end

    METADATA = %w[schema_migrations ar_internal_metadata].freeze
    SEARCH = "post_search_index"
    SEARCH_SHADOWS = %w[post_search_index_data post_search_index_idx
      post_search_index_content post_search_index_docsize post_search_index_config].freeze
    BATCH_ROWS = 500
    BATCH_BYTES = 8 * 1024 * 1024
    PARAM_LIMIT = 60_000

    def initialize(source:, target:)
      @path = File.expand_path(source.to_s)
      @target = target
      @step = "preflight"
    end

    # Owns the transaction. Every row is verified before commit. Returns counts
    # only, never values, passwords, paths or connection details.
    def run!
      validate_source_file!
      initial = file_identity
      uri = "file:#{URI::DEFAULT_PARSER.escape(@path, /[^A-Za-z0-9\/._~-]/)}?mode=ro&immutable=1"
      flags = SQLite3::Constants::Open::READONLY | SQLite3::Constants::Open::URI
      @source = SQLite3::Database.new(uri, flags: flags)
      @source.execute("PRAGMA query_only = ON")
      raise Error, "Source integrity check failed." unless @source.execute("PRAGMA integrity_check") == [["ok"]]
      raise Error, "Source foreign key check failed." unless @source.execute("PRAGMA foreign_key_check").empty?
      validate_target_connection!
      counts = nil
      @target.transaction do
        @step = "target lock"
        # Materialize Active Record's lazy transaction before using the raw
        # PostgreSQL connection for parameterized statements.
        @target.execute("SET LOCAL lock_timeout = '5s'")
        sql("SET LOCAL TIME ZONE 'UTC'")
        sql("SET LOCAL DateStyle = 'ISO, YMD'")
        sql("SET LOCAL bytea_output = 'hex'")
        tables = target_tables
        raise Error, "Target schema is incomplete." unless (METADATA + [SEARCH]).all? { |t| tables.include?(t) }
        sql("LOCK TABLE #{q('schema_migrations')} IN SHARE MODE")
        application = tables - METADATA
        sql("LOCK TABLE #{application.sort.map { |t| q(t) }.join(', ')} IN ACCESS EXCLUSIVE MODE")
        @step = "schema validation"
        validate_schema!(application)
        order, self_keys = dependency_order(application - [SEARCH])
        application.each do |table|
          raise Error, "Target is not empty (#{table})." unless sql("SELECT 1 FROM #{q(table)} LIMIT 1").empty?
        end
        counts = {}
        order.each do |table|
          @step = "copy #{table}"
          counts[table] = copy_table(table, self_keys.fetch(table))
        end
        order.each do |table|
          @step = "verify #{table}"
          verify_table!(table, counts.fetch(table))
        end
        @step = "search rebuild"
        search_count = rebuild_search!
        @step = "sequence restart"
        order.each { |table| restart_sequence!(table) }
        @step = "source stability"
        validate_source_file!
        raise Error, "Source changed during transfer." unless file_identity == initial
        counts = { tables: counts, rows: counts.values.sum, posts: counts.fetch("posts"), search_rows: search_count }
      end
      counts
    rescue Error
      raise
    rescue StandardError
      # Database exceptions can include the offending row or SQL parameters.
      raise Error, "Transfer failed during #{@step}. The target transaction was rolled back.", cause: nil
    ensure
      @source&.close
      @source = nil
    end

    private

    def validate_source_file!
      stat = File.lstat(@path)
      parent = File.stat(File.dirname(@path))
      unless File.realpath(@path) == @path && stat.file? && stat.nlink == 1 && stat.uid == Process.euid &&
          (stat.mode & 0o077).zero? && parent.uid == Process.euid && (parent.mode & 0o077).zero?
        raise Error, "Use a private, owned regular snapshot in a private directory."
      end
      if %w[-wal -shm -journal].any? { |suffix| File.exist?(@path + suffix) }
        raise Error, "Use a stopped standalone snapshot without SQLite sidecar files."
      end
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP
      raise Error, "Cannot access the private snapshot."
    end

    def file_identity
      stat = File.stat(@path)
      [stat.dev, stat.ino, stat.size, stat.mtime, stat.ctime]
    end

    def validate_target_connection!
      unless @target.adapter_name == "PostgreSQL" && @target.open_transactions.zero?
        raise Error, "Use a PostgreSQL connection outside any transaction."
      end
      unless @target.raw_connection.transaction_status == PG::PQTRANS_IDLE
        raise Error, "Use an idle PostgreSQL connection."
      end
      role = sql(<<~SQL).first
        SELECT bool_or(rolsuper), current_setting('session_replication_role'),
          count(*) FROM pg_roles WHERE rolname IN (current_user, session_user)
      SQL
      unless role && [false, "f", "false"].include?(role[0]) && role[1] == "origin" && role[2].to_i.between?(1, 2)
        raise Error, "Use a non-superuser connection with normal constraint enforcement."
      end
      unless sql("SELECT count(*) FROM unnest(current_schemas(false))").first.first.to_i == 1
        raise Error, "Use one explicit target schema."
      end
      invalid = sql(<<~SQL).first.first.to_i
        SELECT count(*) FROM pg_constraint c
        JOIN pg_namespace n ON n.oid = c.connamespace
        WHERE n.nspname = current_schema() AND c.contype = 'f' AND NOT c.convalidated
      SQL
      disabled = sql(<<~SQL).first.first.to_i
        SELECT count(*) FROM pg_trigger t
        JOIN pg_constraint c ON c.oid = t.tgconstraint
        JOIN pg_namespace n ON n.oid = c.connamespace
        WHERE n.nspname = current_schema() AND c.contype = 'f' AND t.tgenabled NOT IN ('O', 'A')
      SQL
      raise Error, "Target foreign keys must be validated and enabled." unless invalid.zero? && disabled.zero?
    end

    def q(name)
      @target.quote_column_name(name.to_s)
    end

    def sql(statement, params = [])
      @target.raw_connection.exec_params(statement, params).values
    end

    def target_tables
      @target.tables.sort
    end

    def source_tables
      definition = @source.get_first_value("SELECT sql FROM sqlite_schema WHERE type = 'table' AND name = ?", [SEARCH])
      unless definition&.match?(/\ACREATE VIRTUAL TABLE\b.*\bUSING fts5\s*\(/im)
        raise Error, "Source search index is not the expected FTS5 table."
      end
      shadow = @source.execute("PRAGMA table_list").select { |row| row[2] == "shadow" }.map { |row| row[1] }
      @source.execute("SELECT name FROM sqlite_schema WHERE type = 'table'").flatten
        .reject { |name| name.start_with?("sqlite_") || (SEARCH_SHADOWS.include?(name) && shadow.include?(name)) }.sort
    end

    def validate_schema!(application)
      unless source_tables == (application + METADATA).sort
        raise Error, "Source and target table sets differ."
      end
      source_versions = @source.execute("SELECT version FROM schema_migrations ORDER BY version").flatten
      target_versions = sql("SELECT version FROM schema_migrations ORDER BY version").flatten
      unless source_versions.any? && source_versions == target_versions
        raise Error, "Source and target migration versions differ."
      end
      @columns = {}
      @primary_keys = {}
      (application - [SEARCH]).each do |table|
        raise Error, "Unexpected table name." unless table.match?(/\A[a-z][a-z0-9_]*\z/)
        source_columns = @source.execute("PRAGMA table_info(#{q(table)})")
        columns = @target.columns(table)
        unless source_columns.map { |c| c[1] }.sort == columns.map(&:name).sort
          raise Error, "Column names differ for #{table}."
        end
        columns.each do |column|
          source_type = source_columns.find { |c| c[1] == column.name }[2].downcase
          allowed = case column.type
          when :integer then /int/
          when :string, :text then /char|text|clob/
          when :binary then /blob|binary/
          when :boolean then /bool/
          when :datetime, :timestamp then /datetime|timestamp/
          when :date then /date/
          when :json, :jsonb then /json/
          else raise Error, "Unsupported column type in #{table}."
          end
          raise Error, "Column types differ for #{table}.#{column.name}." unless allowed.match?(source_type)
        end
        pk = @target.primary_key(table)
        source_pk = source_columns.select { |c| c[5].to_i > 0 }.map { |c| c[1] }
        if table == "spam_activities"
          keys = %w[day surface signal]
          unique = @target.indexes(table).any? { |index| index.unique && index.columns == keys && index.where.nil? }
          duplicates = @source.execute("SELECT 1 FROM #{q(table)} GROUP BY #{keys.map { |k| q(k) }.join(',')} HAVING COUNT(*) > 1 LIMIT 1")
          unless pk.nil? && source_pk.empty? && unique && duplicates.empty? &&
              keys.all? { |key| columns.any? { |column| column.name == key && !column.null } }
            raise Error, "Unsupported key for #{table}."
          end
        elsif !pk.is_a?(String) || source_pk != [pk] ||
            !%i[integer string date].include?(columns.find { |c| c.name == pk }&.type)
          raise Error, "Unsupported primary key for #{table}."
        end
        @columns[table] = columns
        @primary_keys[table] = pk
        source_fks = @source.execute("PRAGMA foreign_key_list(#{q(table)})").map do |r|
          raise Error, "Composite foreign keys are unsupported." unless r[1].to_i.zero?
          [r[3], r[2], r[4]]
        end.sort
        target_fks = @target.foreign_keys(table).map do |fk|
          raise Error, "Composite foreign keys are unsupported." unless fk.column.is_a?(String) && fk.primary_key.is_a?(String)
          [fk.column, fk.to_table, fk.primary_key]
        end.sort
        raise Error, "Foreign keys differ for #{table}." unless source_fks == target_fks
      end
    end

    def dependency_order(tables)
      pending = tables.to_h do |table|
        [table, @target.foreign_keys(table).map(&:to_table).uniq - [table]]
      end
      self_keys = tables.to_h do |table|
        keys = @target.foreign_keys(table).select { |fk| fk.to_table == table }.map do |fk|
          column = @columns.fetch(table).find { |c| c.name == fk.column }
          unless column&.null && fk.primary_key == @primary_keys.fetch(table)
            raise Error, "Non-null or unsupported self-reference in #{table}."
          end
          fk.column
        end
        [table, keys]
      end
      ordered = []
      until pending.empty?
        ready = pending.select { |_, dependencies| (dependencies - ordered).empty? }.keys.sort
        raise Error, "Unsupported foreign key dependency cycle." if ready.empty?
        ready.each { |table| ordered << table; pending.delete(table) }
      end
      [ordered, self_keys]
    end

    def order_clause(table, postgres:)
      pk = @primary_keys.fetch(table)
      keys = pk ? [pk] : %w[day surface signal]
      keys.map do |key|
        column = @columns.fetch(table).find { |c| c.name == key }
        if column.type == :string
          "#{q(key)} COLLATE " + (postgres ? '"C"' : "BINARY")
        else
          q(key)
        end
      end.join(", ")
    end

    def batches(table, names)
      pk = @primary_keys.fetch(table)
      select = names.map { |n| q(n) }.join(", ")
      limit = [BATCH_ROWS, PARAM_LIMIT / names.length].min
      raise Error, "Too many columns in #{table}." if limit.zero?
      rows = []
      bytes = 0
      order = order_clause(table, postgres: false)
      @source.prepare("SELECT #{select} FROM #{q(table)} ORDER BY #{order}") do |statement|
        statement.execute.each do |row|
          size = row.sum { |value| value.is_a?(String) ? value.bytesize : 8 }
          if rows.any? && (rows.length >= limit || bytes + size > BATCH_BYTES)
            yield rows
            rows = []
            bytes = 0
          end
          rows << row
          bytes += size
        end
      end
      yield rows if rows.any?
    end

    def parameter(value, column)
      return nil if value.nil?
      case column.type
      when :binary then "\\x" + value.b.unpack1("H*")
      when :boolean
        raise Error, "Invalid boolean in #{column.name}." unless [0, 1, true, false].include?(value)
        value == 1 || value == true ? "true" : "false"
      when :json, :jsonb
        JSON.parse(value)
        value.to_s
      else value.to_s
      end
    end

    def copy_table(table, self_keys)
      columns = @columns.fetch(table)
      names = columns.map(&:name)
      count = 0
      batches(table, names) do |rows|
        params = rows.flat_map do |row|
          row.each_with_index.map { |value, i| self_keys.include?(names[i]) ? nil : parameter(value, columns[i]) }
        end
        placeholders = rows.each_index.map do |r|
          "(" + columns.each_index.map { |c| "$#{r * columns.length + c + 1}" }.join(",") + ")"
        end.join(",")
        sql("INSERT INTO #{q(table)} (#{names.map { |n| q(n) }.join(',')}) VALUES #{placeholders}", params)
        count += rows.length
      end
      if self_keys.any?
        pk = @primary_keys.fetch(table)
        names = [pk] + self_keys
        batches(table, names) do |rows|
          rows = rows.select { |row| row.drop(1).any? }
          next if rows.empty?
          params = rows.flatten.map { |v| v&.to_s }
          values = rows.each_index.map do |r|
            "(" + names.each_index.map { |c| "$#{r * names.length + c + 1}::bigint" }.join(",") + ")"
          end.join(",")
          assignments = self_keys.map { |key| "#{q(key)} = v.#{q(key)}" }.join(", ")
          sql("UPDATE #{q(table)} AS t SET #{assignments} FROM (VALUES #{values}) AS v(#{names.map { |n| q(n) }.join(',')}) WHERE t.#{q(pk)} = v.#{q(pk)}", params)
        end
      end
      count
    end

    def canonical(value, column, source:)
      return nil if value.nil?
      case column.type
      when :binary then source ? value.b.unpack1("H*") : value
      when :boolean then [true, 1, "1", "t", "true"].include?(value)
      when :integer then Integer(value)
      when :datetime, :timestamp then Time.parse(value.to_s + " UTC").utc.iso8601(6)
      when :date then Date.parse(value.to_s).iso8601
      when :json, :jsonb then JSON.parse(value.to_s)
      else value.to_s
      end
    end

    def verify_table!(table, expected)
      columns = @columns.fetch(table)
      names = columns.map(&:name)
      pk = @primary_keys.fetch(table)
      expressions = columns.map do |column|
        column.type == :binary ? "encode(#{q(column.name)}, 'hex')" : "#{q(column.name)}::text"
      end.join(", ")
      order = order_clause(table, postgres: true)
      pk_column = columns.find { |column| column.name == pk }
      key_expr = pk && (pk_column.type == :string ? "#{q(pk)} COLLATE " + '"C"' : q(pk))
      last = nil
      count = 0
      batches(table, names) do |rows|
        where = last ? " WHERE #{key_expr} > $1" : ""
        offset = pk ? "" : " OFFSET #{count}"
        actual = sql("SELECT #{expressions} FROM #{q(table)}#{where} ORDER BY #{order} LIMIT #{rows.length}#{offset}", last ? [last] : [])
        raise Error, "Row count differs for #{table}." unless actual.length == rows.length
        rows.zip(actual).each do |original, copied|
          columns.each_with_index do |column, i|
            unless canonical(original[i], column, source: true) == canonical(copied[i], column, source: false)
              raise Error, "Row verification failed for #{table}.#{column.name}."
            end
          end
        end
        last = rows.last[names.index(pk)].to_s if pk
        count += rows.length
      end
      actual_count = sql("SELECT count(*) FROM #{q(table)}").first.first.to_i
      raise Error, "Row count differs for #{table}." unless count == expected && actual_count == expected
    end

    def restart_sequence!(table)
      pk = @primary_keys.fetch(table)
      return unless pk
      sequence = sql("SELECT pg_get_serial_sequence($1, $2)", [q(table), pk]).first.first
      return unless sequence
      max = sql("SELECT max(#{q(pk)}) FROM #{q(table)}").first.first.to_i
      sequence_exists = @source.execute("SELECT 1 FROM sqlite_schema WHERE name = 'sqlite_sequence'").any?
      high = sequence_exists ? @source.get_first_value("SELECT seq FROM sqlite_sequence WHERE name = ?", [table]).to_i : 0
      next_id = [max, high, 0].max + 1
      raise Error, "Sequence limit reached for #{table}." if next_id > 9_223_372_036_854_775_807
      # Unlike setval(), ALTER SEQUENCE RESTART is transactional.
      sql("ALTER SEQUENCE #{sequence} RESTART WITH #{next_id}")
    end

    def rebuild_search!
      sql(<<~SQL)
        INSERT INTO post_search_index (post_id, title, body)
        SELECT posts.id, topics.title, COALESCE(posts.subject || ' ', '') || posts.body
        FROM posts JOIN topics ON topics.id = posts.topic_id
        WHERE posts.removed_at IS NULL
      SQL
      expected = sql("SELECT count(*) FROM posts WHERE removed_at IS NULL").first.first.to_i
      actual = sql("SELECT count(*) FROM post_search_index").first.first.to_i
      raise Error, "Search row count differs." unless expected == actual
      actual
    end
  end
end
