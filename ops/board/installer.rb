require "optparse"
require "shellwords"
require "io/console"
require_relative "dependencies"

module Board
  class Installer
    LOCAL_DATABASE = "postgresql:///rubyboard".freeze

    def initialize(input: $stdin, output: $stdout)
      @input = input
      @output = output
      @options = {}
    end

    def run(arguments)
      parser.parse!(arguments)
      raise ArgumentError, "Unexpected arguments. See bin/install --help." unless arguments.empty?
      raise "Run as an unprivileged user. Leave sudo for host administration." if Process.uid.zero? || Process.euid.zero?
      raise "External database overrides are disabled. Use RUBYBOARD_DATABASE_URL for PostgreSQL." if ENV["DATABASE_URL"] || ENV["PRIMARY_DATABASE_URL"]
      @database_url = ENV.delete("RUBYBOARD_DATABASE_URL")
      File.umask(0o077)
      Dir.chdir(Instance::ROOT)
      catch(:cancel) { install_or_check }
    end

    def run_kamal
      unless ENV["RUBYBOARD_KAMAL_HEALTHCHECK"] == "1" && ENV["RUBYBOARD_DATA"] == "/data/board"
        raise "Use the supplied Kamal configuration with a private volume mounted at /data."
      end
      raise "Run kamal app exec --interactive in a private terminal." unless @input.tty? && @output.tty?
      raise "Enter the database URI at the private prompt." if ENV["RUBYBOARD_DATABASE_URL"]
      host = Instance.validate_environment!
      @kamal = true
      run(["--host", host, "--data", ENV.fetch("RUBYBOARD_DATA")])
    end

    def next_steps(host, dir, token)
      command = "bin/board"
      command += " --data #{Shellwords.escape(dir.to_s)}" unless dir.to_s == Instance.default_data
      @output.puts "\nInstalled RubyBoard in #{dir}. Registration starts closed."
      @output.puts "1. Run #{command} serve. The default listener is 127.0.0.1:3000."
      @output.puts "2. Point DNS for #{host} at your HTTPS proxy. Use a valid certificate and forward to the private listener."
      @output.puts "   See docs/first-board.md and ops/examples/nginx.conf. Keep access restricted while setting up."
      @output.puts "3. Open https://#{host}/setup and create the owner. Enrol an authenticator and save recovery codes offline."
      @output.puts "   One-time setup code (expires in 30 minutes): #{token}" if token
      @output.puts "   Get a fresh setup code in a private terminal with #{command} token."
      @output.puts "4. Check #{command} status, then run #{command} backup. Keep the encrypted copy off-host and both keys separately."
    end

    private

    def parser
      OptionParser.new do |options|
        options.banner = "Usage: bin/install [options]\n\nSet up a production RubyBoard installation. Run as the application user."
        options.on("--host HOST", "DNS hostname or https://HOST/") { |host| @options[:host] = host }
        options.on("--data PATH", "Private data directory (default ~/.local/share/rubyboard/board)") { |path| @options[:data] = path }
        options.on("--database BACKEND", Instance::BACKENDS, "postgresql (default) or sqlite") { |value| @options[:database] = value }
        options.on("--empty", "Start with an empty board") { @options[:empty] = true }
        options.on("--starter", "Include starter forums (default)") { @options[:empty] = false }
        options.on("--check", "Run local checks without installing or downloading") { @options[:check] = true }
        options.on("--yes", "Approve the plan and use defaults for omitted options. Requires --host.") { @options[:yes] = true }
        options.on("-h", "--help", "Show this help") do
          @output.puts(options)
          exit
        end
      end
    end

    def install_or_check
      show_title
      if @kamal
        @output.puts "1. Board address: #{ENV.fetch('RUBYBOARD_HOST')}"
        @output.puts "2. Data directory: #{ENV.fetch('RUBYBOARD_DATA')}"
      end
      host = @options[:host] ? hostname_from(@options[:host]) : ask_for_host
      check_only = @options[:check]
      path = data_path
      backend = choose_backend
      url = backend == "postgresql" ? postgres_url : @database_url
      instance = Instance.new(path, backend: backend, database_url: url)
      instance.check_unused_directory!
      instance.backend
      ENV["RUBYBOARD_HOST"] = host
      Instance.validate_environment!
      dependencies = Dependencies.new
      dependencies.check_host!
      empty = @options.fetch(:empty) { choose_forums unless check_only || @options[:yes] }
      show_plan(host, instance, empty) unless check_only
      unless check_only || @options[:yes] || ask("Continue? Type yes to install", "no").casecmp?("yes")
        cancel
      end

      dependencies.prepare!(check_only: check_only || @kamal, output: @output)
      # The prompts use Ruby’s built-in io-console before the bundle exists.
      # Start clean so Bundler can load the version pinned by this release.
      command = [Gem.ruby, "bin/board", "--data", path, "--database", backend, "--guided"]
      command << "--empty" if empty && !check_only
      @output.flush
      exec({ "RUBYBOARD_DATABASE_URL" => url }, *command, check_only ? "preflight" : "init")
    end

    def ask_for_host
      raise ArgumentError, "Supply --host with --yes." if @options[:yes]
      loop do
        return hostname_from(ask("1. Board address (for example forum.example.test)"))
      rescue ArgumentError => error
        @output.puts error.message
      end
    end

    def hostname_from(input)
      host = input.downcase
      host = host.delete_prefix("https://").delete_suffix("/") if host.start_with?("https://")
      raise ArgumentError, "Use a DNS hostname or https://HOST/ without a port, path or query." unless Instance::HOSTNAME.match?(host)
      host
    end

    def choose_forums
      loop do
        case ask("4. Forums (starter or empty)", "starter").downcase
        when "starter" then return false
        when "empty" then return true
        end
        @output.puts "Choose starter or empty forums."
      end
    end

    def data_path
      supplied = @options[:data] || (Instance.default_data if @options[:check] || @options[:yes])
      return validate_path(supplied) if supplied
      loop do
        return validate_path(ask("2. Private data directory", Instance.default_data))
      rescue ArgumentError, RuntimeError, SystemCallError => error
        @output.puts error.message
      end
    end

    def validate_path(path)
      raise ArgumentError, "Choose a data path without control characters." if path.match?(/[[:cntrl:]]/)
      path = File.expand_path(path) if path.start_with?("~/")
      candidate = Instance.new(path)
      candidate.check_unused_directory!
      candidate.dir.to_s
    end

    def choose_backend
      supplied = @options[:database] || ENV["RUBYBOARD_DATABASE"]
      if supplied
        raise ArgumentError, "Choose postgresql or sqlite as the database backend." unless Instance::BACKENDS.include?(supplied)
        return supplied
      end
      return Instance::DEFAULT_BACKEND if @options[:check] || @options[:yes]
      loop do
        choice = ask("3. Database (postgresql or sqlite)", Instance::DEFAULT_BACKEND).downcase
        return choice if Instance::BACKENDS.include?(choice)
        @output.puts "Choose postgresql or sqlite."
      end
    end

    def postgres_url
      if @database_url
        validate_postgres_url(@database_url)
        return @database_url
      end
      if @options[:yes] || !@input.tty?
        raise ArgumentError, "Set RUBYBOARD_DATABASE_URL to your dedicated PostgreSQL database before continuing."
      end
      @output.puts "   Use a dedicated empty database. Need to create one? See docs/first-board.md."
      if @kamal
        @output.puts "   Paste the connection URI accessible from the container."
      else
        @output.puts "   Press Enter for #{LOCAL_DATABASE} on this machine, or paste your connection URI."
      end
      loop do
        input = @input.noecho do
          @output.print "   PostgreSQL URI (hidden): "
          @output.flush
          @input.gets
        end
        @output.puts
        cancel unless input
        url = input.chomp
        return LOCAL_DATABASE if url.empty? && !@kamal
        validate_postgres_url(url)
        return url
      rescue ArgumentError => error
        @output.puts error.message
      end
    end

    def validate_postgres_url(url)
      unless url.bytesize <= 8192 && !url.match?(/[[:space:][:cntrl:]]/) &&
          url.match?(%r{\Apostgres(?:ql)?://[^/?#]*/[^/?#]+(?:\?[^#]*)?\z})
        raise ArgumentError, "Use a PostgreSQL URI beginning with postgresql:// and including the database name."
      end
    end

    def ask(label, default = nil)
      @output.print "#{label}#{" [#{default}]" if default}: "
      @output.flush
      value = @input.gets&.strip
      cancel unless value
      value.empty? && default ? default : value
    end

    def cancel
      @output.puts "Cancelled. No changes made."
      throw :cancel
    end

    def show_title
      if @output.tty?
        @output.puts " .-------.   RubyBoard Setup"
        @output.puts " | .---. |   Disk 1 of 1"
        @output.puts " | | :D| |   You can hang up the modem now."
        @output.puts " '-------'"
        @output.puts
      else
        @output.puts "RubyBoard setup"
      end
    end

    def show_plan(host, instance, empty)
      @output.puts "\nBoard     https://#{host}"
      @output.puts "Data      #{instance.dir}"
      @output.puts "Database  #{instance.postgresql? ? 'PostgreSQL' : 'SQLite'}"
      if instance.postgresql?
        @output.puts "          Local socket, database rubyboard" if instance.database_url == LOCAL_DATABASE
        @output.puts "          The connection URI will be saved in the private data directory."
      end
      @output.puts "Forums    #{empty ? 'Empty' : 'Six starter forums'}"
      @output.puts "Gems      #{ENV.fetch('BUNDLE_PATH', Dependencies::LOCAL_PATH)} (download locked gems if needed)" unless @kamal
    end
  end
end
