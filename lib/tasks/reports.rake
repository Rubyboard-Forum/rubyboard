namespace :reports do
  desc "Delete expired report snapshots"
  task purge_evidence: :environment do
    puts "Expired snapshots deleted: #{ReportEvidence.purge_expired! + ImportedHistory.purge_expired!}"
  end
end
