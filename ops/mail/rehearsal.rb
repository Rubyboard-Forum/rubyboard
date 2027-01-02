require_relative "../board/instance"
require_relative "relay"
require "tmpdir"
require "securerandom"
require "rack/mock_request"
require "nokogiri"

module MailRehearsal
  # Route real forms through production middleware, without a network client.
  class Visitor
    ORIGIN = "https://#{BOARD}"

    def open(path)
      page = Nokogiri::HTML5(request(path, 200).body)
      @csrf = page.at_css('meta[name="csrf-token"]')&.[]("content")
      raise "Missing CSRF token." unless @csrf
      page.at_css('input[name="token"]')&.[]("value")
    end

    def request(path, status, fields = nil)
      options = { "HTTP_HOST" => BOARD, "HTTP_ORIGIN" => ORIGIN, "HTTP_COOKIE" => @cookie.to_s, "REMOTE_ADDR" => "127.0.0.1" }
      options[:params] = fields.merge(authenticity_token: @csrf) if fields
      response = Rack::MockRequest.new(Rails.application).request(fields ? "POST" : "GET", ORIGIN + path, options)
      raise "Unexpected #{response.status} for #{path.split('?').first}" unless response.status == status
      cookie = Array(response["set-cookie"]).find { |v| v.start_with?("__Host-rubyboard=") }
      @cookie = cookie.split(";").first if cookie
      response
    end

    def submit(path, **fields)
      request(path, 303, fields)
    end
  end

  class Run
    def call
      raise "Refusing an external rehearsal database." if ENV.values_at("DATABASE_URL", "PRIMARY_DATABASE_URL", "RUBYBOARD_DATABASE_URL").any? ||
        ENV["RUBYBOARD_DATABASE"] != "sqlite"
      Dir.chdir(Board::Instance::ROOT)
      Dir.mktmpdir("rubyboard-mail-") do |tmp|
        password = SecureRandom.hex(32)
        @relay = Relay.new(password)
        @relay.open do
          boot(tmp, password)
          verify_tls
          registration
          recovery
          notifications
          suppression
        end
      ensure
        ActiveRecord::Base.connection_pool.disconnect! if defined?(ActiveRecord::Base)
      end
      puts "PASS  Disposable SMTP rehearsal complete."
    end

    private

    def boot(tmp, password)
      ENV["RUBYBOARD_DATA"] = File.realpath(tmp) + "/board"
      ENV["RUBYBOARD_HOST"] = BOARD
      ENV["RUBYBOARD_MAIL_LIMIT"] = "20"
      raise "Isolated installation failed." unless system("bin/board", "--database", "sqlite", "init", out: File::NULL)
      instance = Board::Instance.new(backend: "sqlite").check_directory!
      File.open(instance.key("smtp"), "wx", 0o600) { |out| out.puts(password) }
      ENV["RUBYBOARD_SMTP_HOST"] = HOST
      ENV["RUBYBOARD_SMTP_USER"] = USER
      ENV["RUBYBOARD_MAIL_FROM"] = FROM
      ENV["RUBYBOARD_RUNTIME"] = "board"
      ENV["SECRET_KEY_BASE"] = instance.secret("rails", 64)
      require_relative "../../config/environment"
      check(Rails.env.production? && Member.connection_db_config.adapter == "sqlite3" &&
        File.identical?(Member.connection_db_config.database, instance.database) &&
        !Member.exists? && ActionMailer::Base.perform_deliveries && ActionMailer::Base.delivery_method == :smtp,
        "isolated production database and SMTP transport")
      secret = SecureRandom.hex(16)
      OwnerSetup.install!(token: OwnerSetup.issue!, board_name: "Club", tagline: "Community", owner_name: "Caretaker",
        password: secret, password_confirmation: secret)
      RegistrationSetting.configure!("open")
    end

    def check(value, label)
      raise "Failed: #{label}" unless value
      puts "PASS  #{label}"
    end

    def verify_tls
      %i[no_tls untrusted mismatch].each do |mode|
        @relay.trust_ca if mode == :mismatch
        @relay.capture(mode) do
          begin
            AccountMailer.recovery(Member.new(email: "transport-#{mode}@example.test"), SecureRandom.hex(16)).deliver_now
            raise "Unsafe SMTP handshake."
          rescue Net::SMTPUnsupportedCommand
            raise unless mode == :no_tls
          rescue OpenSSL::SSL::SSLError
            raise if mode == :no_tls
          end
        end
      end
      check(MailBudget.used == 3, "refused missing STARTTLS, untrusted issuer and wrong hostname before AUTH")
    end

    def link(message, path)
      raise "Incorrect sender or recipient." unless message.from == [FROM] && message.destinations == [READER]
      prefix = "#{Visitor::ORIGIN}#{path}?token="
      url = message.body.decoded.lines.map(&:strip).find { |line| line.start_with?(prefix) }
      raise "Missing HTTPS link for #{path}." unless url
      URI.parse(url).request_uri
    end

    def registration
      guest = Visitor.new
      guest.open("/registration/new")
      message = @relay.capture { guest.submit("/verification", email: READER) }
      path = link(message, "/registration/new")
      password = SecureRandom.hex(16)
      guest.submit("/registration", token: guest.open(path), name: "Reader", password: password, password_confirmation: password)
      @member = Member.find_by!(email: READER)
      guest.request(path, 303)
      check(@member.verified? && @member.matches_password?(password), "authenticated STARTTLS and single-use registration link")
    end

    def recovery
      # Move the isolated registration attempt past the resend cooldown.
      AccountMailAttempt.update_all(attempted_at: 61.seconds.ago)
      guest = Visitor.new
      guest.open("/password/new")
      message = @relay.capture { guest.submit("/password", email: READER) }
      path = link(message, "/password/edit")
      password = SecureRandom.hex(16)
      guest.submit("/password", _method: "patch", token: guest.open(path), password: password, password_confirmation: password)
      guest.request(path, 303)
      guest.open("/session/new")
      guest.submit("/session", email: READER, password: password)
      guest.open("/alerts/email")
      guest.submit("/alerts/email", _method: "patch", frequency: "daily")
      check(@member.reload.matches_password?(password) && AlertMail.sole.frequency == "daily",
        "single-use password reset, new login and daily digest opt-in")
    end

    def notifications
      @owner = Member.find_by!(role: "owner")
      @topic = Forum.first.start_topic(@owner, "Private title", "Secret words @Reader")
      due!
      failed = @relay.capture(:defer) { raise "Expected a retry." unless AlertDispatch.run[:retry] == 1 }
      check(AlertMail.sole.failures == 1 && AlertMail.sole.due_at.future? && AlertDispatch.run.empty?,
        "temporary 451 rejection schedules a delayed retry")
      due!
      message = @relay.capture { raise "Expected successful retry." unless AlertDispatch.run[:sent] == 1 }
      body = message.body.decoded
      check(message.message_id.present? && message.message_id == failed.message_id &&
        body.include?("1 mention") && !body.match?(/Secret words|Private title/) &&
        AlertDispatch.run.empty? && MailBudget.used == 7, "retry keeps Message-ID, omits post details and charges both attempts")
      guest = Visitor.new
      path = link(message, "/alerts/email/unsubscribe")
      token = guest.open(path)
      raise "Opening unsubscribe link changed delivery." unless AlertMail.sole.frequency == "daily"
      guest.submit("/alerts/email/stop", token: token)
      guest.request(path, 404)
      @topic.posts.create!(member: @owner, body: "New mention @Reader")
      check(AlertMail.sole.frequency == "off" && AlertDispatch.run.empty?, "signed unsubscribe requires confirmation and stops mail")
    end

    def suppression
      AlertMail.configure(@member, "hourly")
      @topic.posts.create!(member: @owner, body: "Another mention @Reader")
      due!
      AlertMail.suppress!(READER)
      raise "Suppression bypassed." if AlertMail.configure(@member, "daily") || !AlertDispatch.run.empty?
      AlertMail.suppress!(READER, bounced: false)
      check(AlertMail.sole.frequency == "off" && AlertDispatch.run.empty? && MailBudget.used == 7,
        "verified hard bounce blocks opt-in and clearing it does not resume mail")
    end

    def due!
      AlertMail.sole.update!(due_at: 1.second.ago)
    end
  end
end
