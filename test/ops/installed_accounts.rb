# Run the owner handoff and a verified closure after restoring a private
# snapshot. The install helper refuses a previously used board directory.
require "pty"
require "timeout"
require_relative "install_move_board"

class InstalledAccounts
  def initialize
    @site = ENV.fetch("RUBYBOARD_DATA")
    @parent = File.dirname(@site)
  end

  def run
    owner = Member.sole
    password = SecureRandom.hex(22)
    successor = Member.create!(name: "NextOwner", password: password, password_confirmation: password,
      role: "member", email_less_status: "active")
    handoff = [owner.name, successor.name, owner.name]
    interactive("promote_owner", [successor.name, successor.name], "Owner role granted")
    interactive("relinquish_owner", handoff, "enrolled authenticator", success: false)
    abort "Owner demoted too early." unless owner.reload.staff?
    key = ROTP::Base32.random
    abort "Enrollment failed." unless successor.reload.enrol_second_factor(key, ROTP::TOTP.new(key).now)
    interactive("relinquish_owner", handoff, "Owner access relinquished")
    unless !owner.reload.staff? && owner.sessions.none? && !owner.two_factor_enabled? && successor.reload.staff?
      abort "Owner handoff failed."
    end

    file = File.join(@parent, "verified.zip")
    identity = { "MEMBER_ID" => owner.id.to_s, "MEMBER_NAME" => owner.name, "FILE" => file }
    support_copy(identity.merge("MEMBER_NAME" => successor.name), success: false)
    support_copy(identity.merge("MEMBER_NAME" => nil), success: false)
    abort "Unexpected export." if File.exist?(file)
    support_copy(identity)
    Zip::File.open(file) do |zip|
      profile = JSON.parse(zip.read("profile.json"))
      abort "Wrong account." unless profile.values_at("id", "name") == [owner.id, owner.name]
    end
    support_copy(identity, success: false)
    abort "Public support file." unless File.stat(file).mode & 0o077 == 0

    verify_suspended_copy(owner, identity)
    archive, _, status = Open3.capture3("bin/board", "backup")
    abort "Backup failed." unless status.success?
    @site = File.join(@parent, "recovered")
    _, _, status = Open3.capture3("bin/board", "restore", archive.strip, @site)
    abort "Restore failed." unless status.success?
    task = "reapply_account_closure"
    closure = [owner.id.to_s, owner.name]
    File.open(@site) do |directory|
      abort "Could not hold installation lock." unless directory.flock(File::LOCK_SH | File::LOCK_NB)
      interactive(task, closure, "Board busy", success: false)
    end
    interactive(task, [successor.id.to_s, successor.name], "Owners must arrange", success: false)
    interactive(task, [owner.id.to_s, successor.name], "exact member name", success: false)
    interactive(task, closure, "Account closure applied")
    interactive(task, closure.first(1), "already closed")
    support_copy(identity.merge("FILE" => File.join(@parent, "closed.zip")), success: false)
    abort "Source changed or data exported after closure." if owner.reload.closed? || File.exist?(File.join(@parent, "closed.zip"))
    puts "Installed accounts passed. Enrolled successor, revoked sessions, verified support ZIP, suspended access, closure on offline restore, no export after closure."
  end

  private

  def verify_suspended_copy(member, identity)
    category = Category.create!(name: "Archive")
    public_board = category.forums.create!(name: "Hello", access_mode: "public")
    private_board = category.forums.create!(name: "Members", access_mode: "members")
    public_board.start_topic(member, "Welcome", "Public reminder")
    private_board.start_topic(member, "Meeting", "Private reminder")
    member.update!(suspended_at: Time.current)
    file = File.join(@parent, "suspended.zip")
    support_copy(identity.merge("FILE" => file))
    Zip::File.open(file) do |zip|
      content = zip.read("data.jsonl")
      abort "Wrong support copy visibility." unless content.include?("Public reminder") && !content.include?("Private reminder")
    end
  end

  def support_copy(fields, success: true)
    env = fields.merge("RUBYBOARD_DATA" => @site)
    _, _, status = Open3.capture3(env, "bin/board", "task", "board:member_data")
    abort "Unexpected support export status." unless status.success? == success
  end

  def interactive(task, replies, expected, success: true)
    output = +""
    env = { "RUBYBOARD_DATA" => @site }
    PTY.spawn(env, "bin/board", "task", "security:#{task}") do |reader, writer, pid|
      Timeout.timeout(90) do
        writer.puts(*replies)
        begin
          loop { output << reader.readpartial(4096) }
        rescue EOFError, Errno::EIO
          # End of the pseudo-terminal on macOS and Linux respectively.
        end
        _, status = Process.wait2(pid)
        abort "Unexpected outcome for #{task}, expected #{expected}." unless status.success? == success && output.include?(expected)
      end
    end
  end
end

InstalledAccounts.new.run
