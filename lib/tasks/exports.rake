namespace :board do
  { export: :Portable, archive: :Archive }.each do |task_name, format|
    desc "#{task_name == :export ? 'Private portable data' : 'Public offline pages'} to a new directory at DEST=/absolute/path"
    task task_name => :environment do
      counts = BoardExports.const_get(format, false).new(ENV["DEST"]).run
      puts "Completed #{task_name}. Check SHA256SUMS before use."
      counts.each { |name, count| puts "#{name}: #{count}" }
    rescue BoardExports::InvalidDestination => error
      abort error.message
    end
  end
end
