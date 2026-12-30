require "io/console"

namespace :security do
  desc "Reset the password and authenticator of an active, enrolled owner on a trusted console"
  task recover_owner: :environment do
    console = IO.console
    abort "Use an interactive console." unless console

    console.print "Owner name or email: "
    member = Member.find_by_login(console.gets)
    abort "No eligible owner." unless member&.staff? && member.two_factor_enabled?

    console.print "Type the username #{member.name} to revoke all access and reset its credentials: "
    abort "Cancelled." unless console.gets&.chomp == member.name

    password = console.getpass("New owner password: ")
    abort "Passwords must match." unless password.present? && password == console.getpass("Repeat password: ")

    member.recover_staff_access!(password)
    puts "Credentials replaced. Sign in now to enrol a new authenticator."
  rescue ActiveRecord::RecordInvalid, ArgumentError => error
    abort error.message
  end
end
