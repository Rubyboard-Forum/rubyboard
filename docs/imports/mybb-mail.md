# Bring MyBB private messages and folders over

MyBB 1.8 keeps a separate copy for each person. If the sender still has a message and a recipient deleted theirs, that’s what you get after a [private move](private-moves.md).

A name in **To** or **BCC** can’t bring back a copy. Trash stays out and [unsent drafts](private-correspondence.md#pick-up-unsent-writing) travel separately.

## Check it with two or three logins

- Send a test letter to one visible recipient and one blind recipient. Delete one copy. Check each account’s folder and try the direct link as the person who deleted theirs.
- Move the sender’s copy and a recipient’s copy to different custom folders. Check the names and unread marks independently. A later reply or forward can keep the last action and its date when MyBB knows both.
- If someone sent the same wording twice in one second, check both entries. [Protected history](protected-history.md) can tell them apart on a return using each copy’s recorded ID. Older copies with no recorded IDs may need a closer look.

The sender can see their retained addresses. Each blind recipient’s copy carries only their own blind address, even for an administrator. MyBB requires a visible **To** address, so a BCC-only message can’t go back into MyBB.

## When a copy lands in the default folder

MyBB stores one folder per copy. Multiple labels, an Inbox copy with a label, or a label that won’t fit can fall back to the default folder. An ambiguous self-addressed copy can be skipped.

Bodies come over as literal text. Oversized messages can be skipped whole, and custom MyCode can block the write if it could turn plain text into active markup.

The move sends no new notification. Keep the package for review and use the separate [receipt option](private-mail-receipts.md) if you need old tracking states.
