namespace :board do
  desc "Review or erase privately held image originals on an offline clone"
  task forget_images: :environment do
    abort "Use an offline clone with OFFLINE_COPY=yes" unless ENV["OFFLINE_COPY"] == "yes"
    removal = BoardMove::ImageRemoval.new(ENV["IMAGE_ORIGINAL"])
    apply = ENV["APPLY"]
    result = removal.remove_from_board(apply: apply)
    puts JSON.generate(result.except(:approval))
    puts apply ? "Selected originals removed." : "Review the count and repeat with APPLY=#{result[:approval]}"
  rescue BoardMove::Invalid => error
    abort error.message
  end
end
