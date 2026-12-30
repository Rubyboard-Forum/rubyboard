namespace :alerts do
  desc "Send due alert summaries and retry failed batches"
  task deliver: :environment do
    abort "Mail delivery is disabled. Pending alerts were left in place." unless AlertMailer.perform_deliveries
    totals = AlertDispatch.run
    puts %i[sent skipped retry discarded].map { |key| "#{key}=#{totals[key]}" }.join(" ")
    abort "Alert mail exhausted its retry budget." if totals[:discarded].positive?
  end

  { bounce: true, clear_bounce: false }.each do |action, bounced|
    desc "#{bounced ? 'Suppress' : 'Clear suppression for'} alert mail for a verified bounce address on STDIN"
    task action => :environment do
      print "Address: " if $stdin.tty?
      address = $stdin.gets.to_s.strip
      abort "Enter an email address." unless URI::MailTo::EMAIL_REGEXP.match?(address)
      AlertMail.suppress!(address, bounced: bounced)
      puts bounced ? "Alert emails suppressed." : "Suppression cleared. Alert emails remain off until the member opts in."
    rescue ActiveRecord::RecordNotFound
      abort "No matching account."
    end
  end
end
