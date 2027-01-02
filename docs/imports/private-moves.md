# Move a whole board on a private copy

Use this for a move between forum engines. For a RubyBoard server change, [back up and restore](../server/backup.md). A move package can’t bring an installation back by itself.

Open **Administration → Import & export → Move a whole forum**. Pick a direction and version, then **Show steps**. The first screen tells you who can get in and what you’ll need to check. It hasn’t read your forum yet.

Open the groups you need, choose **Update checklist**, then **Save checklist as text**. Keep the file private if it includes saved catalog IDs.

| Forum | Profile |
| --- | --- |
| phpBB 3.0, 3.1, 3.2, 3.3 | `phpbb30`, `phpbb31`, `phpbb32`, `phpbb33` |
| MyBB 1.8 | `mybb18` |
| SMF 2.0, 2.1 | `smf20`, `smf21` |

## What can I take with me?

Both ways, start with the forums, member records, published discussions, supported polls, pictures and attachments. A private move includes restricted forums. Passwords and sessions stay behind. The destination starts with disabled accounts.

| Forum | Coming into RubyBoard | Going back |
| --- | --- | --- |
| phpBB 3.3 | Keep reports, forum rules or custom BBCode definitions for private review. | Check primary groups and forum password holds. A phpBB foe setting can’t enforce an inbox block. |
| SMF 2.1 | Keep confidential polls, board visits and moderation notices privately. | Check board visits, holidays and inline pictures. Initially no ordinary group can read the imported boards. |
| MyBB 1.8 | Keep help pages, receipts, notepads and staff notes separately. | Review group 7 and forum password holds. You can restore matching ratings and completed receipts. |

These extras need a choice. Open **Migration field guide** for the fields supported by a specific version. Keep the original application, settings and add-ons in your backup.

## Before you start

- [Back up the whole source](native-backup.md), including database, media, private storage, configuration and keys. Restore it somewhere private and check it. Back up the destination too.
- Stop traffic, outbound mail and scheduled jobs on both copies. Keep RubyBoard’s data directory exclusive for the move. Keep old MyISAM sources stopped throughout the read.
- On the PHP host use Ruby 3.3, the RubyBoard libvips tools and `gem install trilogy -v 2.13.3` outside Bundler. Connect to MySQL or MariaDB over a local Unix socket. Use a read-only source account. On a disposable destination give the move account SELECT, INSERT and UPDATE on that board’s database only. Tables the writer changes must be InnoDB.
- Use new real absolute paths without symlinks, with transfer folders owned by you and mode 0700. Keep them on encrypted storage outside the web root. The package can contain readable addresses, private mail and bans. Encrypt transfers and exchange checksums separately. Keep SQL dumps, keys and code outside the package.

Decide what you need before extracting. [Protected history](protected-history.md) requires its own key. It can keep older posts, held material and staff records. For images, files, drafts, inbox rules or letters that can’t live on the destination, read the relevant steps in the checklist. The key alone doesn’t select every optional record.

For [post files](native-media.md) and their original details, review `PRESERVE_POST_FILES=yes`. Use `PRESERVE_HIDDEN_FILES=yes` on the first PHP read if you’re allowed to keep files from pending or removed posts. Stored originals can include location data.

## From a PHP board to RubyBoard

On the stopped PHP copy, substitute your local database, media path and fresh transfer folder. Use the profile for your release. Set `PREFIX` if yours differs from `phpbb_`, `smf_` or `mybb_`. Leave `DB_PASSWORD_FILE` unset for socket authentication. Otherwise use an owner-only password file.

```sh
umask 077
export OFFLINE_COPY=yes
export DB_SOCKET=/run/mysqld/mysqld.sock DB_NAME=club_clone DB_USER=club_reader
export DB_PASSWORD_FILE=/srv/private/reader-password
export MEDIA_ROOT=/srv/private/club-clone
export DIRECTORY=/srv/private/transfer-001
install -d -m 700 "$DIRECTORY"
bin/forum-move read phpbb33 "$DIRECTORY"
bin/forum-move summary "$DIRECTORY"
bin/forum-move inspect "$DIRECTORY"
```

**Summary** checks the package and prints counts without quoting posts or naming members. Add `--es` for Spanish. These are counts in the package, before anything is written.

**Inspect** lists exclusions and the actual tables. In `table_review`, check `no_mapping`, `partial_mapping` and `source_minus_package`. Different counts can be expected. For example, phpBB’s anonymous account and bots aren’t imported as members.

For a new RubyBoard install, `bin/board init --empty` skips the starter forums. Complete `/setup` in private, choose a distinct working owner and finish authenticator setup. Stop it again. The owner must already exist before the import. Existing forums are kept.

Run these in the stopped RubyBoard environment with its normal `RUBYBOARD_DATA`, the copied package, any history key and a new source name. On a development checkout use `bin/rails board:move_in` in place of `bin/board task board:move_in`.

```sh
export OFFLINE_COPY=yes DIRECTORY=/srv/private/transfer-001 SOURCE=camera-club
bin/board task board:move_in
APPLY=reviewed_digest bin/board task board:move_in
bin/board task board:verify_access
```

Run the first command on its own. It tries the changes and rolls them back. Check the `move_summary` line for the stage, skipped records, files on hold and disabled authors. An author record can also represent a guest post.

Read the warnings before replacing `reviewed_digest` with the printed value. Keep the package, source name, options and destination the same. A completed source can’t be applied twice.

RubyBoard checks the new forums, grants and disabled authors before the final commit. Keep both copies offline. After `board:verify_access`, [compare the imported readers](reader-comparison.md) before changing any permissions.

### Older conversations

The default `MESSAGE_HISTORY=recent` only accepts messages within 180 days of sending. If the original policy allows keeping older letters still in a mailbox, set `MESSAGE_HISTORY=retained` before the trial, approval and any resume. Eligible native letters then get 180 days from import, in UTC, while keeping their original dates.

Expired RubyBoard mail can’t be revived. A later RubyBoard move keeps the deadline. If dates cross a cutoff before approval, run the trial again. Check the PHP destination’s own retention before a return.

### Resume a large import

Trial the import normally first. For the approved import on a stopped staging copy, you can run this instead of the ordinary approved command.

```sh
RESUME=yes APPLY=reviewed_digest bin/board task board:move_in
```

After an interruption repeat the identical command with the same package and settings. Keep the board offline until it finishes. If the approval changes or anyone has touched the staged database, restart from a clean clone. A partial import has no final receipt.

## From RubyBoard to a PHP board

Run the private export on the stopped RubyBoard copy with its regular settings and any history key. Review the full package, including restricted forums.

```sh
umask 077
export OFFLINE_COPY=yes DIRECTORY=/srv/private/transfer-002
install -d -m 700 "$DIRECTORY"
bin/board task board:move_out
bin/forum-move summary "$DIRECTORY"
bin/forum-move inspect "$DIRECTORY"
```

On the stopped PHP destination, set the database, prefix, media and private directory variables from the first example for **that** copy. Prepare the separate [history table](protected-history.md) first if you’re keeping archived records.

For optional native settings or saved originals, choose the copy under **Use a saved copy on the destination** when making the checklist. Leave **Keep in protected history only** selected unless you want to restore the value into the PHP application itself. Check `restore_candidates` in the package and `restorations` in the trial.

For [post drafts and their uploads](forum-drafts.md), keep `PRESERVE_DRAFTS=yes` and the history key for the trial, approved write and later read. This matters for optional phpBB draft addresses and SMF 2.0’s offline draft copies. Review deadlines separately for [unsent private mail](private-correspondence.md#pick-up-unsent-writing).

Run the first write and read its report before approving. Use the correct profile on both lines. The optional receipt path must be a new file under a private 0700 directory.

```sh
bin/forum-move write smf21 "$DIRECTORY"
APPLY=reviewed_digest RECEIPT=/srv/private/native-ids.jsonl bin/forum-move write smf21 "$DIRECTORY"
```

The trial rolls back rows and removes staged images. ID counters can still advance. Check `move_summary` for the mapped forums, topics, posts and accounts. Only `committed` means the rows were written. These totals can’t tell you whether the PHP board grants extra access.

Use the same options and warnings for approval. Trust the receipt only after successful exit and its final complete record. It contains original and destination IDs, so keep it private.

If the write crashes, restore the database and media from the same backup before doing another trial. Native writes don’t resume in batches.

Check the destination’s caches, counters and search. Imported accounts are disabled with nondeliverable addresses. No existing account is matched by name. phpBB and MyBB can also put a temporary password on the imported forums. Remove it only during a [reviewed release](moving-access.md).

## Compare the two copies

After the approved move, read back a fresh package on a stopped destination. Keep the original untouched and use the same history key when there is one.

```sh
export OFFLINE_COPY=yes
bin/forum-move compare-content /srv/private/source-001 /srv/private/return-001
```

The comparison checks the package files and prints counts by record type. A change can appear as one missing original and one added replacement. Differences return status 1. The setup owner or a stock welcome topic can also cause differences. Check the reports and ID receipt to explain each one.

Open **Import & export → Review access by source**. You’ll see what arrived and how guest access has changed. Check any wider or unknown permissions against the original. Member access needs its own [reader comparison](reader-comparison.md).

Open **Check the receipt → Received and kept by record type**. Check skipped records, files on hold and the old inventory. Follow an old link to a long topic with a photo. Try the attachment as a guest and a member. Check one poll and both sides of a private conversation.

### Custom profile fields

Archived custom values stay out of public profiles. Use `RESTORE_PROFILE_FIELDS=yes` on both return writes only for reviewed, exactly matching private definitions. The move doesn’t create fields or change who can see them. See [phpBB](phpbb-profile.md), [MyBB](mybb-profile.md) and [SMF](smf-profile.md) for what each can store.

### Custom mail folders

A declared empty folder can come over. A folder name alone never gives access to a letter. RubyBoard can keep up to 32 labels per copy, each up to 100 characters. phpBB and MyBB can use one folder per copy. Check return warnings for labels or names the destination can’t show.

With prepared history, some unsupported labels and placements can return again until the letter expires. A move or deletion on the PHP board can change what comes back. Check the owner’s Inbox and sent folder separately.

### Recipient actions and read times

A reply, a forward and a forwarded message are different things. Some boards can display one marker or keep no read time. Use [protected history](protected-history.md) for details the destination can’t display. A changed action or read time takes precedence. Unread or deleted copies don’t get old read dates.

### Conversation history

A conversation link needs the original verified message relation. Matching subjects aren’t enough. Older letters excluded by retention can leave a conversation without its first message. Check `mail_thread` in the comparison. For different audiences or MyBB, use protected history if you need the original link on a later return.

### Returning group mail

SMF and MyBB can’t show phpBB group addresses, and phpBB can’t address a group that no longer exists. Leave those letters in the private package, or prepare [protected history](protected-history.md) and set `PRESERVE_GROUP_MAIL=yes` for the trial, approved write and later read.

Those saved letters stay out of native mailboxes. A return to RubyBoard checks the original participants and surviving copies. Current group membership can’t add recipients. Original deadlines still apply. Use [offline pruning](protected-history.md#check-the-archive-and-its-deadlines) and your own archive removal policy. [Private attachments](private-correspondence.md#review-attachments-before-anyone-downloads-them) require their own option.

## Claims and redirects

In **Import & export → Review imported accounts**, choose the source and find the exact old account ID. Verify control through the old authenticated service and check holds, bans and staff status. A similar name or an email address alone is insufficient. Leave unresolved or staff identities on hold and ask a second owner to review disputes.

Confirm both checks and enter your password. Deliver the code through the verified private channel. The member has 30 minutes to enter it at `/claim/new` and choose a new password. They start with email-less sign-in and should save [recovery codes](../members/account-lifecycle.md).

To route bookmarks, [set up old links](legacy-links.md). Before switching domains, use fresh sessions as a guest, member, moderator and restricted reader. Check direct URLs, search, images, mail and sign-in. Keep the destination closed until you can explain every difference and restore the old board if needed.
