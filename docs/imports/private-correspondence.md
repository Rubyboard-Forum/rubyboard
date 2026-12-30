# Move private messages, attachments and unsent drafts

Use the [private move](private-moves.md) on stopped copies. Keep the transfer outside the web root, in an operator-only directory with mode 0700. Encrypt it in transit and at rest. The history key covers the encrypted history. The ordinary messages and files in the package are readable.

## Keep the right people and the right deadline

Check the recipients, blind addresses, sent copies and surviving inbox copies on your test import. A move doesn't deliver new messages. An earlier expiry still applies when a letter comes back to RubyBoard.

If a destination can't store a letter, use `PRESERVE_UNDELIVERABLE_MAIL=yes` with [protected history](protected-history.md). A blind-only message with no visible To address is one example on MyBB. Keep attachments with `PRESERVE_MAIL_FILES=yes` and check [group mail separately](private-moves.md#returning-group-mail). Review the affected letters in private before approving.

You can use **Remove my copy**, **Remove sent copy** or **Remove received copy**. Check the message first. A self-addressed letter can have two separate copies. Removing an imported letter's last copy also removes its files.

## Review attachments before anyone downloads them

phpBB can carry eligible private files up to 16 MiB each. Stock SMF and MyBB have no matching private attachment field. A prepared history table can hold the files for a later return with `PRESERVE_MAIL_FILES=yes` on both legs.

Every file returns on hold. On the stopped RubyBoard copy, use `bin/board task board:mail_files` with `OFFLINE_COPY=yes` and the original `SOURCE`. Match the source file ID and SHA-256, inspect the bytes in isolation and review a release before applying its digest.

Test as the sender, a retained recipient and someone outside the conversation. On phpBB, deleting a sent copy can leave that sender able to download while another person's copy survives. Keep the files held if you need stricter access.

## Pick up unsent writing

Open **Messages → Imported drafts**. Copying opens the text with a blank recipient field. The original stays in Drafts. **Get your data** can save the full original if it's too long for the editor.

Use `PRESERVE_DRAFTS=yes` and the history key when you need eligible return details. phpBB's editor holds the text, and the archive can keep addresses, reply links and the earlier expiry.

SMF 2.0 needs the encrypted archive for drafts. SMF 2.1 and MyBB can keep eligible editable drafts.

Check how the other forum expires drafts. RubyBoard normally uses 180 days and respects a shorter saved deadline. `MESSAGE_HISTORY=retained` can include older drafts that still exist on the old board. Returning a draft doesn't start the clock again.
