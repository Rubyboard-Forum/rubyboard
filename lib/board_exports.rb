require "digest"
require "pathname"

# Both formats use one database snapshot, including permissions and JPEGs.
# Never put an owner export in a location served by the application.
module BoardExports
  class InvalidDestination < StandardError; end

  class Writer
    def initialize(destination)
      @directory = Pathname.new(destination.to_s)
      @checksums = {}
      @counts = {}
    end

    def run
      prepare_directory
      ApplicationRecord.uncached do
        ForumAccess.with_request_cache do
          ExportSnapshot.read do
            @board = BoardSetting.current
            @snapshot = Time.current.utc.iso8601(6)
            write_contents
          end
        end
      end
      # Written last. An interruption leaves an incomplete directory without
      # this marker. Never merge with or overwrite a previous export.
      write("SHA256SUMS.partial") do |file|
        @checksums.sort.each { |name, digest| file.puts("#{digest}  #{name}") }
      end
      File.link(@directory.join("SHA256SUMS.partial"), @directory.join("SHA256SUMS"))
      @directory.join("SHA256SUMS.partial").unlink
      @counts
    end

    private

    def prepare_directory
      unless @directory.absolute? && @directory.cleanpath == @directory && @directory.parent.directory? &&
          @directory.parent.realpath == @directory.parent && @directory.parent.stat.owned? &&
          (@directory.parent.stat.mode & 0o022).zero?
        raise InvalidDestination, "Choose an absolute path under an existing, owned directory without shared write access or symlinks."
      end
      if @directory.ascend.include?(Rails.public_path) || @directory.ascend.include?(Rails.public_path.realpath)
        raise InvalidDestination, "Choose a destination outside the public directory."
      end
      @directory.mkdir(0o700)
    rescue Errno::EEXIST
      raise InvalidDestination, "Destination already exists. Choose a new directory."
    end

    def write(name, &block)
      raise ArgumentError unless name.match?(/\A[a-zA-Z0-9_-]+(?:\.[a-z]+)?\z/)
      path = @directory.join(name)
      File.open(path, "wbx", 0o600, &block)
      @checksums[name] = Digest::SHA256.file(path).hexdigest
      name
    end

    def jpeg(name, bytes)
      raise "Invalid stored JPEG" unless bytes&.start_with?(BoardImage::JPEG_HEADER) && bytes.end_with?(BoardImage::JPEG_END)
      write(name) { |file| file.write(bytes) }
    end
  end
end
