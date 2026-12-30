# This file is used by Rack-based servers to start the application.

require_relative "config/environment"

if Rails.env.production? && ENV["RUBYBOARD_KAMAL_HEALTHCHECK"] == "1"
  require_relative "ops/board/kamal_readiness"
  use Board::KamalReadiness
end

run Rails.application
Rails.application.load_server
