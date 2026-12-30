namespace :chat do
  desc "Delete expired chat messages, including inactive rooms"
  task purge: :environment do
    ChatLine.where("created_at <= ?", 24.hours.ago).in_batches.delete_all
  end
end
