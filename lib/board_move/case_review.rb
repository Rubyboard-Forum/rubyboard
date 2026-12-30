module BoardMove
  # The index has no account identifiers, addressees, report text or message
  # content. An independent operator can extract one original for review.
  class CaseReview
    KINDS = (MessageCases::KINDS + %w[smf_approval_queue smf_warning_notice]).freeze

    def self.write(directory, destination, selection: nil)
      unless selection.nil? || (selection.is_a?(String) &&
          /\A[a-f0-9]{32}\.[a-z_]+\.[1-9]\d{0,18}\z/.match?(selection))
        raise Invalid, "Use an exact reference from the case index"
      end
      package = Package.new(directory)
      output = Pathname.new(destination.to_s)
      raise Invalid, "Choose a destination outside the transfer" if output.expand_path.ascend.include?(package.directory)
      package.each { |_| }
      cutoff = Time.now.to_i
      counts = Hash.new(0)
      BoardTransfer.new_file(output) do |file|
        begin
          package.each do |section|
            next unless section["type"] == "history"
            row = section.fetch("record")
            next unless KINDS.include?(row["kind"]) && !HistoryRecord.expired?(row, cutoff)
            reference = row.values_at("origin", "kind", "id").join(".")
            next if selection && reference != selection
            state = status(row)
            counts[state] += 1
            if selection
              raise Invalid, "Ambiguous private case" if counts.values.sum > 1
              file.puts JSON.generate(row)
            else
              index = row.slice("engine", "kind", "table", "id", "time", "expires")
              file.puts JSON.generate(index.merge("reference" => reference, "status" => state))
            end
          end
          raise Invalid, "Case unavailable or expired" if selection && counts.empty?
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

    def self.status(row)
      case row.fetch("kind")
      when MessageCases::FLAG then "unmatched_flag"
      when "smf_approval_queue" then "pending_approval"
      when "smf_warning_notice" then "warning_notice"
      when MessageCases::REPORT
        data = row.fetch("data")
        return data["outcome"] || "open" if row["engine"] == "rubyboard"
        data["report_closed"] == 1 ? "closed" : "open"
      end
    end
  end
end
