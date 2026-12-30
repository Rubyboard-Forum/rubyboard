# Keep old MyBB read receipts

Set `PRESERVE_MAIL_RECEIPTS=yes` when you [read a stopped MyBB 1.8 copy](private-moves.md). That saves outstanding and completed receipts for the received copies still in the mailbox.

MyBB uses the same inactive value for a receipt that was never asked for, declined or stopped. There’s no way to tell those apart later.

Opening an imported letter in RubyBoard doesn’t send a receipt. The record stays with the recipient’s retained copy and original deadline. Deleted copies and sender copies alone can’t establish a receipt.

## Show completed receipts on a MyBB return

Use `RESTORE_MAIL_RECEIPTS=yes` with prepared [protected history](protected-history.md). Both original copies must still be retained and identifiable. The recipient’s copy must be read and its exact recorded opening time must fall within the original lifetime.

An outstanding request stays archived. Recreating it could let the sender cancel an unread delivery or renew a request. Missing read times or a native edit to the receipt can also leave it inactive. Check the `mail_receipt` notices in the move review.
