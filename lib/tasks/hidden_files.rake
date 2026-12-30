namespace :board do
  desc "Review or erase one file belonging to a historical post on a stopped copy"
  task forget_hidden_file: :environment do
    abort "Use an offline clone with OFFLINE_COPY=yes" unless ENV["OFFLINE_COPY"] == "yes"
    selection = BoardMove::HiddenFileSelection.new(ENV["HIDDEN_FILE"])
    apply = ENV["APPLY"]
    result = selection.remove_from_board(apply: apply)
    puts JSON.generate(result.except(:approval))
    puts apply ? "Selected historical file removed." : "Review the counts and repeat with APPLY=#{result[:approval]}"
  rescue BoardMove::Invalid => error
    abort error.message
  end
end
