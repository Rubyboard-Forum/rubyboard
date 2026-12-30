namespace :board do
  { mail_files: "MailFileReview", draft_files: "DraftFileReview" }.each do |task_name, class_name|
    desc "List private file checksums or review one ACTION=release or hold by source FILE_ID on the offline clone"
    task task_name => :environment do
      abort "Use an offline clone with OFFLINE_COPY=yes" unless ENV["OFFLINE_COPY"] == "yes"
      review = BoardMove.const_get(class_name).new(ENV.fetch("SOURCE"))
      if ENV["ACTION"].present?
        result = review.review(ENV.fetch("FILE_ID"), action: ENV.fetch("ACTION"), apply: ENV["APPLY"].presence)
        puts result.to_json
        puts "Check the source file and repeat with APPLY=#{result[:approval]}" unless result[:applied]
      else
        abort "Specify ACTION=release or hold" if ENV["APPLY"].present? || ENV["FILE_ID"].present?
        review.each { |record| puts record.to_json }
      end
    rescue BoardMove::Invalid => error
      abort error.message
    rescue ActiveRecord::Encryption::Errors::Base
      abort "Could not verify private data. Check the original backup and encryption keys."
    end
  end
end
