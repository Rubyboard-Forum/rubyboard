module BoardMove
  # Only the offline operator can open the archive. Keep incomplete output
  # private and present the result only after rechecking the whole package.
  class HistoryReview
    def self.write(directory, destination)
      package = Package.new(directory)
      output = Pathname.new(destination.to_s)
      raise Invalid, "Choose a destination outside the transfer" if output.expand_path.ascend.include?(package.directory)
      package.each { |_| }
      raise Invalid, "No protected history in this transfer" unless package.counts["history"].positive?

      cutoff = Time.now.to_i
      counts = Hash.new(0)
      BoardTransfer.new_file(output) do |file|
        begin
          package.each do |section|
            next unless section["type"] == "history"
            row = section.fetch("record")
            next if HistoryRecord.expired?(row, cutoff)
            # Review lists the parent and checksum once. A large private
            # binary never belongs in the plaintext report.
            next if [HiddenFile::PART, AccessSnapshot::KIND].include?(row["kind"])
            # Complaint evidence needs a separate, single-case selection.
            next if MessageCases::KINDS.include?(row["kind"])
            file.puts JSON.generate(row)
            counts[row.fetch("kind")] += 1
          end
          file.flush
          file.fsync
        rescue StandardError
          file.close
          output.unlink if output.file?
          raise
        end
      end
      counts.sort.to_h
    end
  end
end
