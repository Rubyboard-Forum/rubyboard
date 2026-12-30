# Open the moved forums one permission at a time

Imported forums start held, imported accounts start disabled and imported groups have no grants. Group labels can get a suffix when names collide. Use the receipt and original IDs to tell them apart.

## Check the stopped copy

Immediately after the approved import, keep the same board environment, `DIRECTORY`, `SOURCE` and history key. Run this before claims or permission edits.

```sh
OFFLINE_COPY=yes bin/board task board:verify_access
```

This checks assignments and the initial hold against the package and receipt. If it exits unsuccessfully, stop and check the differences. After opening a forum you should expect it to report changes.

For original rule details, write a private review file on the same clone. It can contain addresses, ban data and reasons.

```sh
install -d -m 700 /private/move-review
SOURCE=club-old FILE=/private/move-review/access.jsonl bin/board task board:access_review
```

The file must be new and outside the web root. On a development checkout use `bin/rails board:access_review` with the same variables. A missing local ID means the item wasn’t mapped.

## Decide who gets access

In **Import & export → Review access by source**, use **Compare guest and member access**. Rebuild only the grants you’ve reviewed in the permissions editor. Check a denied parent, a private child forum, a direct topic link, search and an image. Use [the original access comparison](reader-comparison.md) for a second check.

Look at staff, active or expired restrictions and claims separately. Pending memberships and named roles don’t confer new privileges. Unknown or conflicting account status, including MyBB posting flags or consent holds, needs review in the old application. Keep those claims paused.

## On a PHP destination

phpBB and MyBB can add temporary forum password holds. SMF starts with no allowed groups. Clear holds only during the approved release and check the original role assignments yourself. A migrated active direct ban may follow a newly imported account. Address bans, exclusions and scoped restrictions still need review.

Assign a proper default group before activating anyone. Imported phpBB accounts start without a primary group and MyBB accounts begin in group 7. Clear old sessions and rebuild permissions and forum caches. Try fresh sessions for a permitted reader and a denied one, including direct links and search.
