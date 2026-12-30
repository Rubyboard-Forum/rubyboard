require "io/console"

namespace :security do
  desc "Promote an existing active account to board owner on this machine"
  task promote_owner: :environment do
    console = IO.console
    abort "Use an interactive console." unless console
    console.print "Member name or email of the active account: "
    member = Member.find_by_login(console.gets)
    original_name = member&.name
    abort "No eligible account." unless member&.login_allowed? && !member.staff?
    console.print "Type #{member.name} to grant owner access and end active sessions: "
    abort "Cancelled." unless console.gets&.chomp == member.name

    member.with_lock do
      abort "Account changed. Start over." unless member.login_allowed? && !member.staff? && member.name == original_name
      member.update!(role: "owner", reset_nonce: nil)
    end
    puts "Owner role granted. Sign in again to set up an authenticator."
  end
end

namespace :security do
  desc "Relinquish an owner's role after verifying another active owner is enrolled"
  task relinquish_owner: :environment do
    console = IO.console
    abort "Use an interactive console." unless console
    console.print "Member name of the owner relinquishing access: "
    owner = Member.find_by_login(console.gets)
    console.print "Member name of the remaining owner: "
    successor = Member.find_by_login(console.gets)
    unless owner&.staff? && successor&.staff? && owner != successor && successor.login_allowed? && successor.two_factor_enabled?
      abort "A distinct active owner with an enrolled authenticator is required."
    end
    console.print "Type #{owner.name} to relinquish owner access and end active sessions: "
    confirmation = console.gets&.chomp
    Member.transaction do
      owner.lock!
      successor.lock!
      unless owner.staff? && owner.name == confirmation && successor.staff? && successor.login_allowed? && successor.two_factor_enabled?
        abort "Account changed or confirmation did not match."
      end
      owner.update!(role: "member", otp_secret: nil, last_otp_at: nil, otp_recovery_digests: [],
        password_recovery_digests: [], reset_nonce: nil)
    end
    puts "Owner access relinquished. The former owner may now sign in as a regular member."
  end

  desc "Reapply a previously verified account closure to an offline restored database"
  task reapply_account_closure: :environment do
    console = IO.console
    abort "Use an interactive console." unless console
    console.print "Member ID from the independently recorded closure: "
    id = console.gets.to_s.strip
    abort "A numeric member ID is required." unless id.match?(/\A[1-9][0-9]{0,18}\z/)
    member = Member.find(id)
    if member.closed?
      puts "This account is already closed."
      next
    end
    console.print "Type the exact recorded name for member ##{member.id} (#{member.name}): "
    AccountClosure.reapply!(member, confirmation: console.gets&.chomp)
    puts "Account closure applied to member ##{member.id}."
  rescue AccountClosure::Invalid, ActiveRecord::RecordNotFound => error
    abort error.message
  end
end
