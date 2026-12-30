namespace :board do
  desc "Preview removal of one protected access snapshot (SOURCE and ACCESS_SNAPSHOT)"
  task forget_access: :environment do
    abort "Use an offline clone with OFFLINE_COPY=yes" unless ENV["OFFLINE_COPY"] == "yes"
    action = BoardMove::AccessSnapshotRemoval.new(source: ENV["SOURCE"], origin: ENV["ACCESS_SNAPSHOT"])
    result = action.run(apply: ENV["APPLY"])
    puts JSON.generate(snapshot_parts: result[:snapshot_parts])
    if result[:removed]
      puts "Access snapshot removed. Current permissions are unchanged."
    else
      puts "No changes. Review before rerunning with APPLY=#{result[:approval]}"
    end
  rescue BoardMove::Invalid => error
    abort error.message
  end

  desc "Check imported access evidence, group assignments and holds on the offline clone"
  task verify_access: :environment do
    abort "Use an offline clone with OFFLINE_COPY=yes" unless ENV["OFFLINE_COPY"] == "yes"
    result = BoardMove::AccessCheck.new(ENV.fetch("DIRECTORY"), source: ENV.fetch("SOURCE")).run
    puts JSON.generate(result)
    abort "Access changed or evidence is incomplete. Keep this copy offline." unless result[:ok]
  rescue BoardMove::Invalid, ActiveRecord::Encryption::Errors::Decryption, JSON::ParserError
    abort "Cannot verify access. Check the original package, source name, receipt and history key."
  end

  desc "Write private imported access evidence for one source (SOURCE and FILE)"
  task access_review: :environment do
    source = ENV.fetch("SOURCE")
    scope = ImportedAccessRecord.where(source: source)
    abort "No access records for that source." unless scope.exists?
    BoardTransfer.new_file(ENV.fetch("FILE")) do |out|
      scope.order(:position).each do |record|
        out.puts JSON.generate({ source: source, local_group: record.local_group_id,
          local_member: record.local_member_id, local_forum: record.local_forum_id, record: record.fields })
      end
    end
    puts "Private review file created. The access policy has not changed."
  end
end

namespace :board do
  desc "Compare guest and imported reader permissions with the original private package"
  task compare_readers: :environment do
    abort "Use an offline clone with OFFLINE_COPY=yes" unless ENV["OFFLINE_COPY"] == "yes"
    counts = ImportedAccessReport.write(source: ENV.fetch("SOURCE"), package: ENV.fetch("DIRECTORY"), file: ENV.fetch("FILE"))
    puts JSON.generate(counts)
    puts "Keep the report private. Check uncertain and changed permissions on both installations."
  rescue KeyError, ActiveRecord::RecordNotFound, BoardMove::Invalid,
         ImportedAccessComparison::Incomplete, SystemCallError
    abort "Cannot compare permissions. Check the original package, source, history key, mappings and new private output path."
  end
end
