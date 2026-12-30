# Keep old board visits, subscriptions and crawler totals

On a stopped SMF 2.0 or 2.1 copy, choose just the options you need for the [private read](private-moves.md). Keep the history key separate from the transfer.

- `PRESERVE_BOARD_READS=yes` keeps a member’s board-level visit marker. Their place inside a topic is separate.
- `PRESERVE_SUBSCRIPTIONS=yes` keeps dates, status and reminder flags for old subscriptions. Vendor references, payment details and credentials stay out. This won’t bill anyone or renew access.
- `PRESERVE_CRAWLERS=yes` keeps the crawler’s aggregate hits by date and when it was last seen.

## Test a visit marker

Try a board someone visited just before one more post appeared. RubyBoard looks for a mapped published post in that board and keeps the later post unread. If the ordering or anchor is unclear, the unread indicator stays as it was.

On a return to a stopped SMF copy, `RESTORE_BOARD_READS=yes` can add a verified marker for a mapped member and board. It leaves an existing marker alone. Other forum engines keep the original in private history.
