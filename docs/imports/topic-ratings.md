# Keep your MyBB topic ratings

Set `PRESERVE_COMMUNITY=yes` on the stopped MyBB 1.8 copy and supply the [private history key](protected-history.md). That keeps the original scores and their voter and thread IDs in protected history. Voter IP addresses stay out.

To put eligible ratings back into MyBB 1.8, include `RESTORE_TOPIC_RATINGS=yes` in the [return trial](private-moves.md#from-rubyboard-to-a-php-board).

The topic must be published, the voter must be a mapped registered member and the score must be an integer from 1 to 5. Anonymous votes, self-ratings, duplicates and conflicts stay archived.

## Check a topic with a few votes

Compare the saved list with the rating count on the new topic. The writer totals actual ratings in the transactional destination tables. It leaves existing votes and feature settings alone. The receipt shows how many were inserted, matched, conflicted or skipped.

If someone later changes or deletes a vote, a subsequent move doesn’t revive the old one. That original score stays in history, and a fresh eligible read can capture the current one.
