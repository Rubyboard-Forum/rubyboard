require_relative "instance"
require_relative "snapshot"
require "net/http"
require "nokogiri"
require "open3"
require "json"
require "socket"
require "uri"

module Staging
  # Exercise the actual TLS listener with separate cookie jars. Only paths,
  # never query strings, credentials or message contents, belong in output.
  class Visitor
    def initialize(stage)
      @stage = stage
    end

    def request(path, status: 200, gate: true, data: nil, headers: {})
      raise "Expected a local path." unless path.start_with?("/")
      client = Net::HTTP.new("127.0.0.1", @stage.port, nil)
      client.use_ssl = true
      client.ca_file = @stage.certificate.to_s
      client.verify_mode = OpenSSL::SSL::VERIFY_PEER
      client.open_timeout = 4
      client.read_timeout = 10
      req = (data ? Net::HTTP::Post : Net::HTTP::Get).new(path)
      req.basic_auth("pilot", @stage.secret("gate", 24)) if gate
      req["Cookie"] = @cookie if @cookie
      if data
        req["Origin"] = @stage.origin
        fields = data.merge(authenticity_token: @csrf)
        if fields.values.any? { |value| value.is_a?(File) }
          req.set_form(fields.map { |key, value| [key.to_s, value] }, "multipart/form-data")
        else
          req.set_form_data(fields)
        end
      end
      headers.each { |k, v| req[k] = v }
      response = client.request(req)
      raise "#{path.split('?').first}: expected #{status}, got #{response.code}" unless response.code.to_i == status
      if (cookie = response["set-cookie"])
        raise "Unsafe session cookie" unless cookie.start_with?("__Host-rubyboard_stage=") &&
          cookie.match?(/; secure/i) && cookie.match?(/; httponly/i) && cookie.match?(/samesite=lax/i)
        @cookie = cookie.split(";").first
      end
      response
    end

    def open(path)
      page = request(path, headers: { "Accept" => "text/html", "Sec-Fetch-Dest" => "document" })
      html = Nokogiri::HTML5(page.body)
      @csrf = html.at_css('meta[name="csrf-token"]')&.[]("content")
      raise "Missing CSRF token on #{path.split('?').first}" unless @csrf
      html
    end

    def submit(path, **data)
      request(path, status: 303, data: data)["location"]
    end

    def login(name, password)
      open("/session/new")
      submit("/session", email: name, password: password)
    end
  end

  class Rehearsal
    def run
      Dir.chdir(Instance::ROOT)
      %w[RUBYBOARD_ADDONS RAILS_MASTER_KEY].each { |key| ENV.delete(key) }
      Dir.mktmpdir("rubyboard-rehearsal-") do |tmp|
        @root = Pathname.new(tmp)
        ENV["RUBYBOARD_STAGE_PORT"] = TCPServer.open("127.0.0.1", 0) { |s| s.addr[1].to_s }
        @stage = Instance.new(@root.join("first"))
        @log = @root.join("server.log")
        @private_values = []
        @stage.provision!
        @stage.activate!
        raise "Cannot prepare isolated database." unless system("bin/rails", "db:prepare", "db:seed", out: File::NULL)
        require_relative "../../config/environment"
        check(Rails.env.staging? && Member.connection_db_config.adapter == "sqlite3" &&
          File.identical?(Member.connection_db_config.database, @stage.database), "database isolation")
        check(Member.count.zero? && Forum.count == 6 && Member.registration_mode == "invite", "fresh install, invitation only")
        verify_diagnostics

        serve(@stage) do
          access
          owner = staff
          first = invite(owner, "Maple")
          second = invite(owner, "Hazel")
          thread(owner, first, second)
          recovery(owner)
          @snapshot = Snapshot.new(@stage).create
          check(@snapshot.size.positive? && (@snapshot.stat.mode & 0o077).zero?, "encrypted online backup while server was running")
        end

        restored = restore
        serve(restored) do
          visitor = Visitor.new(restored)
          reset = visitor.request(@reset_link, status: 303)
          invite = visitor.request(@unused_invite, status: 303)
          check(reset["location"].end_with?("/password/new") && invite["location"].end_with?("/registration/new"), "old reset and invitation links rejected")
          check(visitor.open("/topics/#{@topic.id}?page=10").text.include?(@edited), "restored discussion served over TLS")
          check(visitor.open("/search?q=lookout").at_css(".row"), "restored search index")
          check(visitor.login("Hazel", @passwords.fetch("Hazel")) == restored.origin + "/", "restored member sign-in")
          check(Digest::SHA256.hexdigest(visitor.request(@image_url).body) == @image_sha, "restored protected JPEG")
          check(Digest::SHA256.hexdigest(visitor.request(@avatar_url).body) == @avatar_sha, "restored photo avatar")
          check(visitor.open("/drafts").text.include?(@draft), "private draft decrypted after restore")
          check(visitor.open("/posts/#{@reply.id}/history").text.include?(@original), "revision decrypted after restore")
          staff = Visitor.new(restored)
          check(staff.login("Caretaker", @owner_password).end_with?("/two-factor/new") &&
            !staff.open("/two-factor/new").at_css("#setup-key"), "restored staff account still requires second factor")
        end
        check(@private_values.none? { |s| @log.read.include?(s) }, "no test passwords, tokens or private draft in server log")
        ActiveRecord::Base.connection_pool.disconnect!
      end
      puts "PASS  Disposable local staging rehearsal complete."
      true
    end

    private

    def check(value, label)
      raise "Failed: #{label}" unless value
      puts "PASS  #{label}"
    end

    def verify_diagnostics
      output, _, result = Open3.capture3("bin/rails", "board:status")
      raise "Cannot read staging diagnostics." unless result.success?

      status = JSON.parse(output)
      check(status["environment"] == "staging" && status["database_adapter"] == "SQLite" &&
        status["database_bytes"].to_i.positive? && status["migrations_pending"] == false, "SQLite staging diagnostics")
    end

    def serve(instance)
      # A fresh process reads only the target instance's keys and configuration.
      pid = spawn({ "RUBYBOARD_STAGE_DIR" => instance.dir.to_s, "SECRET_KEY_BASE" => nil },
        "bin/staging", "serve", out: [@log.to_s, "a"], err: [:child, :out])
      begin
        ready = 100.times.any? do
          begin
            Visitor.new(instance).request("/", gate: false, status: 401)
            true
          rescue Errno::ECONNREFUSED
            if Process.waitpid(pid, Process::WNOHANG)
              pid = nil
              raise "Staging failed to start."
            end
            sleep 0.1
            false
          end
        end
        raise "Staging startup timed out." unless ready
        yield
      ensure
        begin
          Process.kill("TERM", pid) if pid
          Process.wait(pid) if pid
        rescue Errno::ESRCH, Errno::ECHILD
          # Already exited.
        end
      end
    end

    def access
      guest = Visitor.new(@stage)
      page = guest.open("/")
      sheet = page.at_css('link[rel="stylesheet"]')["href"]
      ["/", "/session/new", "/composer.js", sheet].each { |path| guest.request(path, gate: false, status: 401) }
      guest.request(sheet)
      guest.request("/", headers: { "Host" => "other.example.test" }, status: 403)
      guest.request("/", headers: { "X-Forwarded-For" => "127.0.0.1" }, status: 403)
      guest.request("/local-inbox", status: 404)
      Visitor.new(@stage).request("/session", data: { email: "pilot" }, status: 422)
      check(page.text.include?("Private staging") && !page.text.include?("Local inbox"), "TLS, host and password gates, protected assets, CSRF, no web inbox")
      check(guest.open("/registration/new").text.include?("invite-only"), "no public registration form")
      guest.submit("/verification", email: "guest@example.test")
      check(Invitation.count.zero? && @stage.mailbox.children.empty?, "public signup cannot send mail")
    end

    def staff
      @owner_password = SecureRandom.hex(16)
      @private_values << @owner_password << @stage.secret("gate", 24)
      Member.create!(name: "Caretaker", role: "owner", email: "caretaker@example.test",
        verified_at: Time.current, password: @owner_password)
      owner = Visitor.new(@stage)
      owner.login("Caretaker", @owner_password)
      key = owner.open("/two-factor/new").at_css("#setup-key").text
      @private_values << key
      response = owner.request("/two-factor", data: { otp_code: ROTP::TOTP.new(key).now })
      check(response.body.include?("Save your recovery codes"), "owner authenticator enrollment")
      owner.open("/invitations")
      owner.request("/admin/registration", data: { _method: "patch", mode: "automatic" }, status: 403)
      check(Member.registration_mode == "invite", "owner cannot reopen staging signup")
      owner.submit("/invitations", email: "outside@example.invalid")
      check(Invitation.count.zero? && @stage.mailbox.children.empty?, "recipient outside the test domain rejected")
      owner
    end

    def captured_link
      before = @stage.mailbox.children
      yield
      files = @stage.mailbox.children - before
      raise "Expected one private test message." unless files.one? && (files.first.stat.mode & 0o077).zero?
      message = Mail.read(files.first.to_s)
      link = message.body.decoded.lines.map(&:strip).find { |line| line.start_with?(@stage.origin + "/") }
      raise "Missing local HTTPS mail link." unless link
      @private_values << URI.decode_www_form(URI(link).query).to_h.fetch("token")
      URI(link).request_uri
    end

    def invite(owner, name)
      @passwords ||= {}
      password = @passwords[name] = SecureRandom.hex(16)
      @private_values << password
      path = captured_link { owner.submit("/invitations", email: "#{name.downcase}@example.test") }
      member = Visitor.new(@stage)
      token = member.open(path).at_css('input[name="token"]')["value"]
      member.submit("/registration", token: token, name: name, password: password, password_confirmation: password)
      member.request(path, status: 303)
      check(member.login(name, password) == @stage.origin + "/", "one-use invitation and login for #{name}")
      member
    end

    def thread(owner, first, second)
      forum = Forum.find_by!(name: "General Discussion")
      first.open("/forums/#{forum.id}/topics/new")
      first.submit("/forums/#{forum.id}/topics", submission_key: SecureRandom.uuid, markup: "markdown",
        body_title: "Trail journal", body: "**First day** at the lookout.")
      @topic = Topic.sole
      path = "/topics/#{@topic.id}"
      second.open(path)
      author = Member.find_by!(name: "Maple")
      # Seed only the intervening posts. The two endpoints exercise normal HTTP forms.
      Post.transaction { 98.times { |i| @topic.posts.create!(member: author, body: "Walk #{i+2}") } }
      another = Visitor.new(@stage)
      another.login("Hazel", @passwords.fetch("Hazel"))
      unread = another.request("#{path}/unread", status: 302)
      check(unread["location"].end_with?("#post-#{@topic.posts.second.id}"), "cross-session first unread post")
      quote = another.open("#{path}?page=10&quote=#{@topic.posts.last.id}").at_css("#body").text
      raise "Quote missing." unless quote.include?("Walk 99")
      @original = "Reached the ridge."
      @edited = "Reached the ridge before sunset."
      another.submit("#{path}/posts", body: quote + @original, markup: "markdown", submission_key: SecureRandom.uuid)
      @reply = @topic.posts.last
      post = "/posts/#{@reply.id}"
      another.open("#{post}/edit")
      another.submit(post, _method: "patch", revision_number: "0", body: quote + @edited, markup: "markdown")
      link = first.request(post, status: 302)["location"]
      check(@topic.posts.count == 100 && link.end_with?("?page=10#post-#{@reply.id}") &&
        first.open("#{path}?page=10").text.include?(@edited), "post 100, quotation, author edit and stable permalink")
      first.request("#{post}/history", status: 403)
      # Exercise real multipart forms, the HTTPS upload gate and the
      # permission check on the resulting image, before locking the topic.
      sample = Instance::ROOT.join("app/assets/images/mountains.png")
      File.open(sample, "rb") do |file|
        another.submit("#{post}/images", image: file, alt_text: "Lookout above the valley")
      end
      @image_url = "#{post}/images/#{PostImage.sole.id}"
      photo = first.request(@image_url)
      check(photo.content_type == "image/jpeg" && photo["cache-control"].include?("no-store"), "protected post image")
      @image_sha = Digest::SHA256.hexdigest(photo.body)
      another.open("/profile/avatar/edit")
      File.open(sample, "rb") { |file| another.submit("/profile/avatar", _method: "patch", avatar_upload: file) }
      avatar_owner = Member.find_by!(name: "Hazel")
      @avatar_url = "/members/#{avatar_owner.id}/avatar/#{avatar_owner.avatar_version}"
      avatar = first.request(@avatar_url)
      check(avatar.content_type == "image/jpeg", "avatar upload over TLS")
      @avatar_sha = Digest::SHA256.hexdigest(avatar.body)
      owner.open("#{path}/edit")
      owner.submit(path, _method: "patch", title: @topic.title, locked: "1", reason: "Update topic placement and replies", pin_scope: "none")
      @draft = "Draft #{SecureRandom.hex(8)}"
      @private_values << @draft
      another.submit("#{path}/posts", body: @draft, markup: "markdown", submission_key: SecureRandom.uuid)
      check(@topic.reload.locked? && @topic.posts.count == 100 && Draft.sole.body == @draft, "staff lock prevents new posts and preserves the pending draft")
      author.update!(suspended_at: Time.current)
      first.request("/drafts", status: 303)
      check(author.sessions.empty?, "suspension revokes the first member's sessions")
    end

    def recovery(owner)
      @unused_invite = captured_link { owner.submit("/invitations", email: "spare@example.test") }
      guest = Visitor.new(@stage)
      guest.open("/password/new")
      @reset_link = captured_link { guest.submit("/password", email: "hazel@example.test") }
      check(guest.open(@reset_link).at_css('input[name="token"]'), "password reset captured with a private TLS link")
      @stage.dir.join("files/probe.txt").write("Private recovery fixture\n")
    end

    def restore
      backup = Snapshot.new(@stage)
      damaged = @root.join("damaged.rbs")
      FileUtils.cp(@snapshot, damaged)
      File.open(damaged, "r+b") { |f| f.pwrite((f.pread(1, 50).ord ^ 1).chr, 50) }
      target = Instance.new(@root.join("restored"))
      begin
        backup.restore(damaged, target)
        raise "Modified snapshot was accepted."
      rescue RuntimeError => e
        raise unless e.message.start_with?("Snapshot authentication failed")
      end
      check(!target.dir.exist?, "tampered backup rejected before extraction")
      backup.restore(@snapshot, target)
      check(target.mailbox.children.empty? && target.secret("gate", 24) != @stage.secret("gate", 24), "fresh gate and empty mailbox")
      check(Digest::SHA256.file(@stage.dir.join("files/probe.txt")) == Digest::SHA256.file(target.dir.join("files/probe.txt")), "restored private file digest")
      SQLite3::Database.open(target.database.to_s, readonly: true) do |db|
        check(db.get_first_value("SELECT COUNT(*) FROM sessions").zero? &&
          db.get_first_value("SELECT COUNT(*) FROM invitations").zero? &&
          db.get_first_value("SELECT COUNT(*) FROM members WHERE otp_recovery_digests != '[]' OR reset_nonce IS NOT NULL OR pending_challenge_digest IS NOT NULL").zero? &&
          db.get_first_value("SELECT COUNT(*) FROM members WHERE suspended_at IS NOT NULL") == 1, "revoked credentials and preserved suspension")
      end
      target
    end
  end
end
