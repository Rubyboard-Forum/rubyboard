module Board
  # Kamal probes the private container over HTTP without the public hostname.
  class KamalReadiness
    PATH = "/_rubyboard/ready"
    HEADERS = { "cache-control" => "no-store", "content-type" => "text/plain" }.freeze

    def initialize(app)
      @app = app
    end

    def call(environment)
      unless environment["REQUEST_METHOD"] == "GET" && environment["PATH_INFO"] == PATH &&
          !environment.key?("HTTP_X_FORWARDED_PROTO")
        return @app.call(environment)
      end

      status = Rails.application.executor.wrap do
        BoardSetting.limit(1).pick(:id)
        200
      rescue ActiveRecord::ActiveRecordError
        503
      end
      [status, HEADERS.dup, []]
    end
  end
end
