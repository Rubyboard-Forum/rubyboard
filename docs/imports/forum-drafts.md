# Bring your unfinished posts with you

Open **Drafts**, choose the original you want and select **Copy text to editor**. This makes a working copy and keeps the original in Drafts until you discard it or it expires.

Two drafts for the same topic stay separate. If you already started an editor copy, opening the original again leaves your new writing alone.

You need posting permission and an open topic to make the copy. **Get your data** can save a readable original even when you can't post there. Losing read access also hides the draft and its files.

## When you're moving the whole board

Set `PRESERVE_DRAFTS=yes` with [protected history](protected-history.md) on the stopped PHP destination. Use it for the test write, approved write and return read.

SMF 2.0 keeps the drafts in the encrypted store. phpBB, MyBB and SMF 2.1 can make editable drafts when their editors and expiry rules can support the original.

Review expiry before importing. An earlier deadline still applies after moving. phpBB and MyBB keep an explicitly expiring forum draft only in protected history. SMF 2.1 uses its board-wide setting and can expire drafts sooner. Keep the key and private transfer for the return read.

## What stays on RubyBoard?

Ask writers to use **Get your data** before the move. The private download includes their draft photos and pictures waiting for approval.

A forum transfer carries the writing. It leaves out private editor photos, reply links and quotes the writer ticked but hasn’t inserted. A selection with no text or poll leaves no draft to move. The transfer lists these counts under warnings. Keep your RubyBoard backup until everyone has checked their writing.

## What about attached files?

A draft file starts on hold, including after a restore. An operator can check its source file ID and SHA-256 on a stopped copy and review a release with `board:draft_files`. Only the writer can download a released file from a draft they can still open.

Copying a draft puts the text in the editor. Add any photo you want to publish yourself.

MyBB is the only supported PHP destination that can install eligible forum draft files. Its reply files can affect the visible attachment count, so those stay private by default. Set `MYBB_DRAFT_COUNTS=accept` on both writes only after reviewing the count change on a copy.
