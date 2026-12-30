namespace :board do
  desc "Add fictional members and discussions to an empty local board"
  task demo: :environment do
    abort "Local development only." unless Rails.env.development?
    load Rails.root.join("db/demo.rb")
  end
end
