# Save old MyBB admin records

Choose this if you need to keep a record of what staff did on MyBB 1.8. It can save selected admin log rows, group promotion history, delayed moderation entries and the subjects and bodies of mass emails. Old actions stay in the archive and none are scheduled again.

On the stopped copy prepare [protected history](protected-history.md), keep its key outside the package, and use the optional private read.

```sh
PRESERVE_STAFF_HISTORY=yes bin/forum-move read mybb18 "$DIRECTORY"
bin/forum-move inspect "$DIRECTORY"
```

Compare the four captured tables and omission counts with the original inventory. A mass email copy doesn’t establish whether it was sent. It has no recipient rules, schedule or delivery counts. Staff-authored message bodies may still contain addresses someone typed in.

## See what was kept

The owner-only import audit shows the counts by category. Member downloads and the ordinary history browser leave these records out. For a full private review, work offline and write to an unused path on encrypted storage.

```sh
bin/forum-move compare-history "$BEFORE" "$RETURNED"
bin/forum-move review-history "$RETURNED" /srv/private/review-001.jsonl
```

That review writes readable history, including other private records. Keep it with the restricted backups. A new read with capture disabled can still recover previously saved encrypted records using the same key.
