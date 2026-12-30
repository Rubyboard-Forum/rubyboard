# Move old poll results

A poll from the old forum imports as a snapshot, even if it was open. The [private move](private-moves.md) keeps the order, labels and exact totals.

Importing a poll leaves its voting closed permanently. Duplicate labels stay on separate lines so their votes don't get mixed up.

RubyBoard accepts up to 255 archived choices and a 255-character question. Each label can be up to 65,535 UTF-8 bytes, with 512 KiB combined text and a 900 KiB limit for the stored snapshot. Each option can have up to 4,294,967,295 votes.

## Who can see a vote?

Where the old voter log and accounts match, members can see their own choices on polls they can read and in **Get your data**. Everybody else sees the totals. Anonymous votes count toward the totals.

If the linked ballots exceed an option total, the import keeps the totals and drops the linked ballots for that poll.

Compare the ballots and counts separately. SMF can show a different total of distinct voters or different percentages when some voters can't be identified. RubyBoard keeps the original per-choice counts.

## Hidden results and big polls

For an SMF poll with hidden results, choose **Confidential polls** on the first read checklist, or use `PRESERVE_HIDDEN_POLLS=yes`. Prepare [protected history](protected-history.md) and keep the key separate. These results remain offline, with no automatic expiry or appearance in personal downloads.

A PHP destination may have lower limits for text, choices or totals. Check the report before approving. An oversized poll can stay encrypted for a return move using the same key.

If the thread changes or gets a replacement poll, keep the old archive. It may be the only copy of that poll.
