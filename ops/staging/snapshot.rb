require_relative "instance"
require_relative "../snapshot_io"

module Staging
  class Snapshot < SnapshotIO
    MAGIC = "RubyBoard stage v1\n".b.freeze

    private

    def policy = { "environment" => "staging", "registration" => "invite" }
  end
end
