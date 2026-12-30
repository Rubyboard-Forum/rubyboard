# Keep the old groups, rules and bans on file

Set `PRESERVE_ACCESS=yes` on a stopped PHP destination if you need all packaged groups, memberships, rules and bans to come back on another move. The writer saves those records in encrypted history. Current permissions still need [their own review](moving-access.md).

The snapshot can include old IP and email rules, expired restrictions and private reasons. It has no automatic expiry. Only keep it if you can manage that data and its separate [history key](protected-history.md).

## Save it during the normal return

Prepare the history table and set the [offline move environment](private-moves.md#from-rubyboard-to-a-php-board). Keep the same package and settings for both writes. This example uses SMF 2.1.

```sh
export PRESERVE_ACCESS=yes
bin/forum-move write smf21 "$DIRECTORY"
APPLY=reviewed_digest RECEIPT=/srv/private/ids.jsonl bin/forum-move write smf21 "$DIRECTORY"
bin/forum-move check-history smf21 "$HISTORY_KEY_FILE"
```

Check the `archived_access` counts in the receipt. An empty set creates no snapshot. Read back into a new private directory with the key to check the original packaged rules.

```sh
bin/forum-move read smf21 "$RETURNED"
bin/forum-move inspect "$RETURNED"
bin/forum-move compare-access "$DIRECTORY" "$RETURNED"
```

If the move went through RubyBoard, use the original package, the exact source name and the intermediate RubyBoard export.

```sh
bin/forum-move compare-access "$BEFORE" "$RETURNED" --via club "$DIRECTORY"
```

## Inspect or remove the saved copy

Use a new private path for the readable report. Delete that copy when you’ve finished.

```sh
bin/forum-move review-access "$RETURNED" /srv/private/access-review.jsonl
```

With `OFFLINE_COPY=yes`, set `ACCESS_SNAPSHOT` to the 32-character ID from that report. On the PHP host run `bin/forum-move forget-access smf21 "$HISTORY_KEY_FILE"`. For a RubyBoard development copy use `SOURCE=club bin/rails board:forget_access`. Review the part count first, then repeat with the printed `APPLY` digest. This removes one saved generation. Handle earlier exports, backups and later copies separately.
