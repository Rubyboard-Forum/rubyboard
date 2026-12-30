namespace :board do
  # The first disabled imported identity would otherwise close /setup.
  task installed_owner: :environment do
    if Rails.env.production? && !Member.where(role: "owner").any?(&:login_allowed?)
      abort "No active owner. Recover an existing owner or restore a clean pre-import backup." if Member.exists?
      abort "Finish owner setup at /setup before importing. Stop the board again and run the preview again."
    end
  end

  desc "Export guest-readable discussions to FILE (optional FORUMS=1,2)"
  task transfer: :environment do
    ids = ENV["FORUMS"]&.split(",")&.map { |id| Integer(id, 10) }
    path = ENV.fetch("FILE")
    counts = BoardTransfer::Export.run(path, ids: ids, include_private: ENV["INCLUDE_PRIVATE"] == "yes")
    puts "Discussion text only. Attachments, polls, credentials, permissions and messages are separate."
    puts counts.to_json
  end

  desc "Preview the import of FILE under SOURCE=name. Repeat with APPLY=reviewed_digest to commit."
  task import: :installed_owner do
    job = BoardTransfer::Import.new(ENV.fetch("FILE"), source: ENV.fetch("SOURCE"))
    apply = ENV["APPLY"].presence
    counts = job.run(apply: apply)
    puts "#{job.reader.engine} · #{counts.to_json} · #{job.authors.size} disabled authors · #{job.renamed} aliases"
    puts apply ? "Imported into owner-only forums." : "Rolled back. Review before rerunning with APPLY=#{job.reader.digest}"
  end

  desc "Private support copy for a verified member (MEMBER_ID, MEMBER_NAME and FILE)"
  task member_data: :environment do
    id = ENV["MEMBER_ID"].to_s
    name = ENV["MEMBER_NAME"].to_s
    path = ENV["FILE"].to_s
    unless /\A[1-9][0-9]{0,18}\z/.match?(id) && name.present? && path.present?
      abort "Set MEMBER_ID, the exact verified MEMBER_NAME and a new private FILE."
    end

    # Read the identifier and assemble the copy from the same snapshot.
    # This second identifier catches operator typos. It cannot verify a requester.
    file = Member.transaction do
      member = Member.find_by(id: id)
      abort "Check the account ID and exact name." unless member && member.name == name
      abort "A closed account cannot be exported." if member.closed?
      PersonalArchive.new(member).build
    end
    begin
      BoardTransfer.new_file(path) { |out| IO.copy_stream(file, out) }
    ensure
      file.close
    end
  rescue BoardTransfer::Invalid, Errno::EEXIST
    abort "Choose a new file in a private directory outside the web root."
  end
end
