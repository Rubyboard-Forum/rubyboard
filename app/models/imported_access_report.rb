# Create one private report on a stopped RubyBoard copy. IDs can be
# reconciled with the operator's receipt without exporting account names.
class ImportedAccessReport
  def self.write(source:, package:, file:)
    destination = Pathname.new(file)
    raise BoardMove::Invalid if destination.ascend.include?(Pathname.new(package).realpath)
    counts = { readers: 0, disabled: 0, pairs: 0, review: 0, wider: 0, uncertain: 0 }
    ApplicationRecord.uncached do
      ApplicationRecord.transaction do
        comparison = ImportedAccessComparison.new(source, package: package)
        BoardTransfer.new_file(destination) do |out|
          begin
            comparison.each_reader do |reader|
              counts[:readers] += 1
              counts[:disabled] += 1 if reader.disabled?
              comparison.entries(reader) do |entry|
                counts[:pairs] += 1
                counts[:review] += 1 if entry.includes?("review")
                counts[:wider] += 1 if entry.includes?("wider")
                counts[:uncertain] += 1 if entry.before.value?(nil)
                out.puts JSON.generate(engine: comparison.engine, original_member: reader.original_id,
                  local_member: reader.member&.id, reader: reader.guest? ? "guest" : reader.disabled? ? "disabled" : "member",
                  original_forum: entry.original_id, local_forum: entry.forum.id, original: entry.before, current: entry.current,
                  differences: ImportedAccessComparison::ACTIONS.to_h { |action| [action, entry.change(action)] },
                  notes: entry.notes)
              end
            end
            out.flush
            out.fsync
          rescue StandardError
            out.close
            destination.unlink
            raise
          end
        end
      end
    end
    counts
  end
end
