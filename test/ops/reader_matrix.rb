# Reuse the native return-trip fixtures with a disposable RubyBoard database.
abort "Use an empty disposable test database." unless Rails.env.test? && ENV["DISPOSABLE_TEST"] == "yes" &&
  Member.none? && Forum.none? && Category.none?
source = Pathname.new(ARGV.fetch(0)).realpath
BoardMove::ENGINES.each do |engine|
  ApplicationRecord.transaction do
    path = source.join(engine)
    trial = BoardMove::Import.new(path, source: engine, message_history: "retained")
    trial.run
    BoardMove::Import.new(path, source: engine, message_history: "retained").run(apply: trial.approval)
    Dir.mktmpdir("reader-") do |dir|
      file = Pathname.new(dir).join("readers.jsonl")
      result = ImportedAccessReport.write(source: engine, package: path, file: file)
      raise "Wrong reader count" unless result[:readers] == 1 + ArchiveIdentity.where.not(status: "guest").count
      raise "Wrong forum count" unless result[:pairs] == Forum.count * result[:readers]
      raise "Changed guest permissions" unless result[:wider].zero?
      raise "Unexpected login" unless result[:disabled] == result[:readers] - 1
      rows = file.each_line.map { |line| JSON.parse(line) }
      raise "Duplicate pair" unless rows.map { |r| r.values_at("original_forum", "original_member") }.uniq.size == result[:pairs]
      raise "Wrong access result" unless rows.all? do |row|
        row["engine"] == engine && row["current"].values.all? { |right| row["reader"] == "guest" ? right == false : right.nil? }
      end
      puts JSON.generate(profile: engine, checked: result)
    end
    raise ActiveRecord::Rollback
  end
end
