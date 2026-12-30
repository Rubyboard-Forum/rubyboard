namespace :messages do
  desc "Delete expired private messages and message reports"
  task purge_expired: :environment do
    PrivateMessage.purge_expired!
  end
end
