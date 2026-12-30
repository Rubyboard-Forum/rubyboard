# Keep old versions and staff records private

Decide what you need before the first [private export](private-moves.md). The optional archive can carry earlier post text, removed replies, reports and staff decisions. A move without the key reports what’s left out. An old forum with an existing archive needs the key that goes with it.

## Set up the stopped copy

Create a key once in an owner-only directory outside the web root, application, uploads and transfer folder. Keep a separate recovery copy.

```sh
umask 077
install -d -m 700 /srv/board-keys
export HISTORY_KEY_FILE=/srv/board-keys/club.history OFFLINE_COPY=yes
bin/forum-move history-key "$HISTORY_KEY_FILE"
```

Set the same key and `OFFLINE_COPY=yes` on each host. Send the key separately and encrypt the entire transfer directory. Other files in it can carry readable private data.

For a PHP destination, configure its offline database first. Prepare the history table once before the trial. Its account table must use InnoDB. Use that destination’s profile in place of `smf21`.

```sh
bin/forum-move prepare-history smf21 "$HISTORY_KEY_FILE"
bin/forum-move check-history smf21 "$HISTORY_KEY_FILE"
bin/forum-move write smf21 "$DIRECTORY"
```

Review the trial, which rolls back the move itself. Keep the same settings and use the exact approval digest for the commit. Back up the prefixed table with that forum. Its saved IDs belong to that installation.

## Check the archive and its deadlines

In RubyBoard open **Import & export → Review access by source**, select your source and open **Imported history**. This view lists dates and IDs. Verified authors can open earlier versions of their readable posts in **Edit history**. Removed material stays out of the forum.

Use `review-history` only if you’re authorized to see every record. It writes plaintext, so use a new path on private encrypted storage and remove the review copy when done. Compare the original with a fresh return export using the same key.

```sh
bin/forum-move review-history "$DIRECTORY" /srv/private/review.jsonl
bin/forum-move compare-history /srv/private/transfer-001 /srv/private/return-001
```

Report snapshots keep their original 90-day deadline. Schedule `bin/board task reports:purge_evidence` as shown in the [operator guide](../server/operator.md). On a stopped PHP copy, review the prune counts and use the digest from the prune command itself.

```sh
bin/forum-move prune-history smf21 "$HISTORY_KEY_FILE"
APPLY=reviewed_digest bin/forum-move prune-history smf21 "$HISTORY_KEY_FILE"
bin/forum-move check-history smf21 "$HISTORY_KEY_FILE"
```

Backups and past exports need their own cleanup. [Private messages](private-correspondence.md), [drafts](forum-drafts.md) and [uploads on removed posts](native-media.md#decide-what-to-keep-before-the-first-read) have separate choices. If verification fails, stop and check the key and installation details before trying again on a clean copy.
