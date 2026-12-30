require "test_helper"
require_relative "../../ops/board/instance"
require_relative "../../ops/board/postgres"

class PostgresSettingsTest < ActiveSupport::TestCase
  test "peer authentication and encoded password values canonicalize without changing the connection target" do
    peer = Board::Postgres.new("postgresql://local_user@/board_test?host=/safe/path")
    uri = URI.parse(peer.rails_url)
    assert_equal "/board_test", uri.path
    assert_equal "local_user", URI.decode_www_form(uri.query).to_h.fetch("user")
    assert_equal "/safe/path", URI.decode_www_form(uri.query).to_h.fetch("host")
    assert_equal peer.rails_url, Board::Postgres.new(peer.rails_url).rails_url

    server = Board::Postgres.new("postgresql://local_user:a%20b%2Bc%25@db.example.test/board?sslmode=verify-full")
    options = URI.decode_www_form(URI.parse(server.rails_url).query).to_h
    assert options.fetch("password") == "a b+c%", "The connection must retain the exact decoded password"
    assert_equal "verify-full", options.fetch("sslmode")
  end

  test "remote connections check certificates for database work and backups" do
    server = Board::Postgres.new("postgresql://writer@db.example.test/club")
    query = URI.decode_www_form(URI.parse(server.rails_url).query).to_h
    assert_equal "verify-full", query["sslmode"]
    %w[disable allow prefer require verify-ca].each do |mode|
      assert_raises(ArgumentError) { Board::Postgres.new("postgresql://db.example.test/club?sslmode=#{mode}") }
    end
    Board::Postgres.new("postgresql://127.0.0.1/club?sslmode=disable")
  end

  test "an older destination skips only the unsupported pg_restore setting in the header" do
    server = Board::Postgres.new("postgresql:///board_test")
    preamble = "-- PostgreSQL database dump\n\n\\restrict testkey\nSET lock_timeout = 0;\n"
    setting = "SET transaction_timeout = 0;\n"
    rows = "SELECT pg_catalog.set_config('search_path', '', false);\nCOPY posts (body) FROM stdin;\n#{setting}\\.\n"
    Dir.mktmpdir do |root|
      path = Pathname(root).join("restore.sql")
      path.binwrite(preamble + setting + rows)
      server.send(:adapt_restore_header, path, 17)
      assert_equal preamble + setting + rows, path.binread
      server.send(:adapt_restore_header, path, 16)
      assert_equal preamble + "--  transaction_timeout = 0;\n" + rows, path.binread
      path.binwrite(preamble + rows)
      server.send(:adapt_restore_header, path, 15)
      assert_equal preamble + rows, path.binread
    end
  end

  test "connection strings cannot route through a service or use a different database than the URI path" do
    %w[postgresql:///board?service=alternate postgresql:///board?dbname=other
      postgresql:///board?host=primary,secondary postgresql:///].each do |url|
      assert_raises(ArgumentError) { Board::Postgres.new(url) }
    end
  end

  test "PostgreSQL credentials are private and cannot be overwritten with an environment override" do
    Dir.mktmpdir do |root|
      path = File.join(root, "board")
      url = "postgresql:///rb_private_test?host=/safe/path"
      instance = Board::Instance.new(path, backend: "postgresql", database_url: url).provision!
      assert_equal "postgresql\n", instance.dir.join("database").read
      assert_equal 0o600, instance.key("database-url").stat.mode & 0o777
      assert Board::Instance.new(path).database_url == url
      assert_raises(RuntimeError) { Board::Instance.new(path, backend: "sqlite").check_directory! }
      assert_raises(RuntimeError) do
        Board::Instance.new(path, database_url: "postgresql:///other").database_url
      end
      assert Board::Instance.new(path).database_url == url
      instance.key("database-url").chmod(0o644)
      assert_raises(RuntimeError) { Board::Instance.new(path).database_url }
    end
  end
end
