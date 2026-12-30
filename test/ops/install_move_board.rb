# Run in a new directory with mail disabled. A successful check leaves an
# installed destination for the rest of the private migration rehearsal.
require "open3"
require "securerandom"

File.umask(0o077)
data = ENV.fetch("RUBYBOARD_DATA")
abort "Use an unused, disposable directory and the example host." unless
  ENV["DISPOSABLE_TEST"] == "yes" && ENV["RUBYBOARD_HOST"] == "club.example.org" &&
  data.start_with?("/") && !File.exist?(data) && !File.symlink?(data) &&
  ENV.values_at("RUBYBOARD_SMTP_HOST", "DATABASE_URL", "PRIMARY_DATABASE_URL", "RUBYBOARD_DATABASE_URL").all?(&:nil?)
ENV["RUBYBOARD_DATABASE"] = "sqlite"

output, _, result = Open3.capture3("bin/board", "init", "--empty")
code = output[/^One-time setup code: (\S+)/, 1]
abort "Blank install failed." unless result.success? && code
abort "Existing board overwritten." if Open3.capture3("bin/board", "init", "--empty").last.success?
File.open(data) do |directory|
  abort "Cannot simulate a running board." unless directory.flock(File::LOCK_SH | File::LOCK_NB)
  %w[board:move_in board:move_out board:forget_images board:forget_hidden_file].each do |task|
    _, errors, status = Open3.capture3("bin/board", "task", task)
    abort "Missing offline lock on #{task}." if status.success? || !errors.include?("Board busy")
  end
end
%w[board:import board:move_in].each do |task|
  _, errors, status = Open3.capture3("bin/board", "task", task)
  abort "Missing owner check on #{task}." if status.success? || !errors.include?("Finish owner setup")
end

ENV["RAILS_ENV"] = ENV["RACK_ENV"] = "production"
ENV["RUBYBOARD_RUNTIME"] = "board"
require_relative "../../config/environment"
require "action_dispatch/testing/integration"

abort "Unexpected starter content." if Category.exists? || Forum.exists? || Member.exists?
session = ActionDispatch::Integration::Session.new(Rails.application)
session.host!(ENV.fetch("RUBYBOARD_HOST"))
session.https!

def form_for(session, path, action)
  session.get(path)
  form = Nokogiri::HTML(session.response.body).at_css(%(form[action="#{action}"]))
  abort "Could not open #{path} (#{session.response.status})." unless session.response.ok? && form
  form
end

def submit(session, form, **fields)
  token = form.at_css('input[name="authenticity_token"]')["value"]
  session.post(form["action"], params: fields.merge(authenticity_token: token))
end

password = SecureRandom.hex(22)
setup = form_for(session, "/setup", "/setup")
submit(session, setup, token: code, board_name: "Test Workshop", tagline: "Moving day", owner_name: "FixtureOwner",
  password: password, password_confirmation: password)
abort "Owner setup failed (#{session.response.status})." unless session.response.status == 303 &&
  OwnerSetup.none? && Member.sole.role == "owner" && Member.sole.login_allowed?
session.get("/setup")
abort "Setup still open." unless session.response.not_found?

login = form_for(session, "/session/new", "/session")
submit(session, login, email: "FixtureOwner", password: password)
abort "Missing authenticator challenge." unless session.response.status == 303 && session.response.location.end_with?("/two-factor/new")
enrollment = form_for(session, "/two-factor/new", "/two-factor")
submit(session, enrollment, otp_code: ROTP::TOTP.new(enrollment.at_css("#setup-key").text).now)
abort "Authenticator enrollment failed." unless session.response.ok? && Member.sole.two_factor_enabled?
session.get("/admin")
abort "Owner could not open administration." unless session.response.ok?
puts "Blank install and offline locks passed. Both imports required setup. One owner enrolled an authenticator and opened administration."
