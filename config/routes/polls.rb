post "topics/:topic_id/poll/votes", to: "polls#vote", as: :poll_votes
post "topics/:topic_id/poll/close", to: "polls#close", as: :close_poll
