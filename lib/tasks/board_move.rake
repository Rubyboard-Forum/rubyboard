namespace :board do
  desc "Export the private board to a new 0700 directory on a stopped clone"
  task move_out: :environment do
    abort "Use an offline clone with OFFLINE_COPY=yes" unless ENV["OFFLINE_COPY"] == "yes"
    puts BoardMove::Export.run(ENV.fetch("DIRECTORY")).to_json
    warn "Protected history excluded. Set HISTORY_KEY_FILE to include it." unless ENV.key?("HISTORY_KEY_FILE")
    puts "Sensitive files. Encrypt for transport, restrict access and remove after reconciliation."
  end

  desc "Review a private transfer. Repeat with APPLY=reviewed_digest to import"
  task move_in: :installed_owner do
    abort "Use an offline clone with OFFLINE_COPY=yes" unless ENV["OFFLINE_COPY"] == "yes"
    apply = ENV["APPLY"].presence
    staged = ENV["RESUME"] == "yes"
    klass = staged ? BoardMove::StagedImport : BoardMove::Import
    history = ENV.fetch("MESSAGE_HISTORY", "recent")
    job = klass.new(ENV.fetch("DIRECTORY"), source: ENV.fetch("SOURCE"), message_history: history)
    if history == "retained"
      puts "Retained native mail gets a 180-day reading window from import. Verify the source retention policy."
    end
    if staged
      job.resume!(apply: apply) { |count| puts "Checkpoint at #{count} discussion records" }
    else
      job.run(apply: apply)
    end
    puts job.package.counts.to_json
    puts JSON.generate(move_summary: { stage: apply ? "committed" : "rolled_back",
      results: BoardMove::Summary.imported(job.outcomes), holds: job.holds,
      warnings: job.issues.size, renamed: job.renamed, audience: apply ? "owner_only" : "unchanged" })
    puts JSON.generate(import_outcomes: job.outcomes)
    puts "#{job.renamed} renamed, #{job.issues.size} warnings to review"
    job.issues.each { |issue| puts issue.to_json }
    puts JSON.generate(warnings_by_kind: BoardMove::Inventory.warning_counts(job.issues)) if job.issues.any?
    puts apply ? "Imported with accounts disabled and forums closed to members." : "Rolled back. Review before rerunning with APPLY=#{job.approval}"
  end
end
