# Review an old private message report

Choose an authorised reviewer who wasn't part of the conversation. The history key can reveal private complaints, so keep it and any review files off the website and away from ordinary staff and members.

On a stopped source, set `PRESERVE_MESSAGE_REPORTS=yes` and `HISTORY_KEY_FILE` for the [private export](private-moves.md). phpBB saves the actual report and any snapshot it still has. Its old reports have no built-in expiry. RubyBoard copies keep their original 90-day deadline.

## Look at one case at a time

**Administration → Import & export** shows counts in the import audit. For details, make a private index on a stopped copy. The index lists the original status, times and a reference. It leaves out names, subjects and text.

```sh
umask 077
export OFFLINE_COPY=yes
export HISTORY_KEY_FILE=/srv/board-keys/club.history
install -d -m 700 /srv/private/review
bin/forum-move review-cases /srv/private/transfer-001 /srv/private/review/index.jsonl
```

Use the full reference from the index to open one report in a separate file. Read it as plain text. That file may contain private messages or identify the people involved.

```sh
bin/forum-move review-cases /srv/private/transfer-001 /srv/private/review/selected.jsonl --case REFERENCE
```

Check unresolved cases with the original moderators and agree who will handle each one. The move leaves live cases on the old board and sends no notices. A missing report flag doesn't tell you whether the complaint was resolved.

Remove the plaintext review files after use. Compare the returned archive with `compare-history`, regenerate the index and account for any expiry. [Moving the mailbox copy](private-correspondence.md) follows separate rules.
