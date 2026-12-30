require "optparse"
require_relative "dependencies"

module Board
  class Demo
    SOURCE_FILES = %w[
      ops/board/addons.rb bin/rails config.ru Rakefile config/application.rb config/boot.rb config/environment.rb
      config/environments/development.rb config/routes.rb db/demo.rb db/schema.rb db/seeds.rb
      packages/tactical.zip packages/vinyl.zip public/twemoji/license
    ].freeze
    SOURCE_TREES = {
      "app" => %w[rb erb builder js css png svg],
      "config/initializers" => %w[rb], "config/locales" => %w[yml],
      "config/routes" => %w[rb], "config/field_guides" => %w[json],
      "db/migrate" => %w[rb], "lib" => %w[rb rake css], "packages" => %w[json],
      "public/categories" => %w[svg], "public/twemoji" => %w[txt]
    }.freeze
    PUBLIC_ASSETS = %w[400.html 404.html 406-unsupported-browser.html 422.html 500.html composer.js
      error-pages.css icon.png icon.svg ruby.svg visual.js].freeze
    BUNDLE_ENV = %w[BUNDLE_GEMFILE BUNDLE_PATH BUNDLE_WITHOUT BUNDLE_FROZEN BUNDLE_APP_CONFIG GEM_HOME GEM_PATH].freeze

    def initialize(input: $stdin, output: $stdout)
      @input = input
      @output = output
      @port = 3417
    end

    def run(arguments)
      parser.parse!(arguments)
      raise ArgumentError, "Unexpected arguments. See bin/demo --help." unless arguments.empty?
      raise ArgumentError, "Choose a port from 1024 to 65535." unless (1024..65_535).cover?(@port)
      raise "Run the demo as an unprivileged user." if Process.uid.zero? || Process.euid.zero?
      File.umask(0o077)
      Dir.chdir(Instance::ROOT)
      return unless prepare_dependencies

      Dir.mktmpdir("rubyboard-demo-") do |temporary|
        workspace = Pathname.new(temporary)
        provision(workspace)
        @output.puts "Preparing a temporary board with sample discussions…"
        @output.flush
        raise "Could not prepare the demo board." unless rails(workspace, "db:prepare", "board:demo")
        announce
        unless rails(workspace, "server", "-b", "127.0.0.1", "-p", @port.to_s)
          raise "The demo server stopped. If the port is busy, choose another with --port."
        end
      end
      @output.puts "Demo stopped. This preview was discarded."
    end

    private

    def parser
      OptionParser.new do |options|
        options.banner = "Usage: bin/demo [options]\n\nTake a temporary RubyBoard tour on 127.0.0.1."
        options.on("--port PORT", Integer, "Listen on this local port (default 3417)") { |port| @port = port }
        options.on("--yes", "Approve downloading missing locked gems") { @yes = true }
        options.on("-h", "--help", "Show this help") do
          @output.puts(options)
          exit
        end
      end
    end

    def prepare_dependencies
      dependencies = Dependencies.new
      dependencies.check_host!
      begin
        dependencies.prepare!(check_only: true, output: @output)
        return true
      rescue RuntimeError
        unless @yes
          @output.print "Locked gems are missing. Download them and start the demo? Type yes to continue [no]: "
          @output.flush
          unless @input.gets&.strip&.casecmp?("yes")
            @output.puts "Cancelled. No demo created."
            return false
          end
        end
      end
      dependencies.prepare!(check_only: false, output: @output)
      true
    end

    def provision(workspace)
      SOURCE_FILES.each { |name| copy_source(name, workspace) }
      PUBLIC_ASSETS.each { |name| copy_source("public/#{name}", workspace) }
      SOURCE_TREES.each do |directory, extensions|
        Dir.glob("#{directory}/**/*", base: Instance::ROOT).each do |name|
          copy_source(name, workspace) if extensions.include?(File.extname(name).delete_prefix("."))
        end
      end
      workspace.join("storage").mkdir
      workspace.join("config/database.yml").write(<<~YAML)
        development:
          adapter: sqlite3
          database: storage/demo.sqlite3
          timeout: 5000
      YAML
    end

    def copy_source(name, workspace)
      source = Instance::ROOT.join(name)
      stat = source.lstat
      raise "Unsafe demo source file #{name}." unless stat.file? && stat.nlink == 1 && source.realpath == source
      destination = workspace.join(name)
      destination.dirname.mkpath
      FileUtils.copy_file(source, destination)
    end

    def rails(workspace, *arguments)
      environment = ENV.to_h.slice(*BUNDLE_ENV, "PATH", "LANG", "LC_ALL", "LC_CTYPE", "HOME")
      environment.merge!("RAILS_ENV" => "development", "RACK_ENV" => "development", "PORT" => @port.to_s,
        "TMPDIR" => workspace.to_s)
      pid = Process.spawn(environment, Gem.ruby, "bin/rails", *arguments, chdir: workspace.to_s,
        unsetenv_others: true, pgroup: true)
      _, status = Process.wait2(pid)
      status.success?
    ensure
      stop(pid) if pid && !status
    end

    def stop(pid)
      Process.kill("TERM", -pid)
    rescue Errno::ESRCH
    ensure
      begin
        Process.wait(pid)
      rescue Errno::ECHILD
      end
    end

    def announce
      @output.puts "Open http://127.0.0.1:#{@port}/ in your browser."
      @output.puts "Browse the sample discussions. To post, choose Register and use a fictional email address."
      @output.puts "Open http://127.0.0.1:#{@port}/local-inbox for the sign-up link. Choose your own temporary password."
      @output.puts "Press Ctrl+C to stop the server and discard this preview."
      @output.flush
    end
  end
end
