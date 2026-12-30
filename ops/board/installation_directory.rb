require "fileutils"
require "tmpdir"

module Board
  # The live path only appears once the complete installation has passed its
  # checks. A sibling workspace keeps the rename on the same filesystem.
  module InstallationDirectory
    def prepare_directory!(recover_from: nil)
      check_unused_directory!
      FileUtils.mkdir_p(dir.parent, mode: 0o700)
      Dir.mktmpdir(".rubyboard-install-", dir.parent.to_s) do |workspace|
        candidate = installation_candidate(File.join(workspace, "board"))
        candidate.provision!(recover_from: recover_from)
        result = yield candidate
        check_unused_directory!
        candidate.dir.rename(dir)
        File.open(dir.parent, &:fsync)
        result
      end
    end

    def check_unused_directory!
      check_location!
      raise Errno::EEXIST, dir.to_s if dir.exist? || dir.symlink?
    end

    private

    def installation_candidate(path) = self.class.new(path)
  end
end
