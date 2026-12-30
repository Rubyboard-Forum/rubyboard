require_relative "instance"

module Board
  class Dependencies
    LOCAL_PATH = Instance::ROOT.join(".bundle/rubyboard")

    def self.configure!
      ENV["BUNDLE_GEMFILE"] = Instance::ROOT.join("Gemfile").to_s
      ENV["BUNDLE_PATH"] ||= LOCAL_PATH.to_s if LOCAL_PATH.directory?
      ENV["BUNDLE_WITHOUT"] ||= "development:test"
      ENV["BUNDLE_FROZEN"] = "true"
    end

    def check_host!
      unless RbConfig::CONFIG["host_cpu"] == "x86_64" && RUBY_PLATFORM.include?("-linux") && quiet("getconf", "GNU_LIBC_VERSION")
        raise "This release requires 64-bit x86 Linux with glibc."
      end
      ruby_version = Instance::ROOT.join(".ruby-version").read.strip
      raise "Use Ruby #{ruby_version}. Found #{RUBY_VERSION}." unless RUBY_VERSION == ruby_version
      bundler_version = Instance::ROOT.join("Gemfile.lock").read[/^BUNDLED WITH\n +([^\s]+)$/, 1]
      raise "The release is missing a locked Bundler version." unless bundler_version
      @bundle = Gem.bin_path("bundler", "bundle", bundler_version)
      raise "Install the libvips command-line tools (vips)." unless quiet("vips", "--version")
    rescue Gem::MissingSpecError
      raise "Install Bundler for this Ruby with gem install bundler -v #{bundler_version}."
    end

    def prepare!(check_only:, output:)
      self.class.configure!
      return if quiet(Gem.ruby, @bundle, "check")
      raise "Locked gems are missing. Run bin/install to approve installation." if check_only
      unless quiet("cc", "--version") && quiet("make", "--version")
        raise "Install a C compiler and make to build native gems, then run bin/install again."
      end
      ENV["BUNDLE_PATH"] ||= LOCAL_PATH.to_s
      output.puts "Installing locked gems…"
      unless quiet(Gem.ruby, @bundle, "install", "--local") || system(Gem.ruby, @bundle, "install")
        raise "Bundler could not install the locked gems. Review its output and retry."
      end
    end

    private

    def quiet(*command)
      system(*command, out: File::NULL, err: File::NULL)
    end
  end
end
