namespace :registration do
  desc "Set local sign-up policy (open, automatic, approval, invite or closed)"
  task :mode, [:mode] => :environment do |_, args|
    abort "Local development only." unless Rails.env.development?
    RegistrationSetting.configure!(args[:mode])
    puts "Registration: #{RegistrationSetting::MODES.fetch(Member.registration_mode)}"
    puts "An owner is needed to review requests." if args[:mode] == "approval" && !Member.exists?(role: "owner")
  rescue ArgumentError => error
    abort error.message
  end
end
