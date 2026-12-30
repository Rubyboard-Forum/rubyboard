require "securerandom"

module Staging
  class Mailbox
    def initialize(settings)
      @folder = settings.fetch(:folder)
    end

    def deliver!(message)
      addresses = message.destinations
      unless addresses.one? && addresses.first.match?(/\A[a-z0-9_.+-]+@example\.test\z/i)
        raise ArgumentError, "Use a fictional @example.test recipient."
      end
      path = @folder.join("#{Time.now.utc.strftime('%Y%m%d%H%M%S')}-#{SecureRandom.hex(8)}.eml")
      File.open(path, "wbx", 0o600) { |f| f.write(message.encoded) }
    end
  end
end
