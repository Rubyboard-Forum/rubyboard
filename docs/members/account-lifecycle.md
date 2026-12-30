# Get back into your account or close it for good

If you've forgotten your password, open **Use a password recovery code** on the sign-in page. Enter your member name, an unused `rb-` code from your printable sheet and a new password.

A successful reset spends that code and signs out all your devices. Staff still need their second factor where required.

If you can sign in, open **Edit profile → Password recovery codes** and confirm your current password to generate a new sheet. Keep the eight codes somewhere private.

A new sheet cancels every older code. If you use an authenticator, keep its [separate recovery sheet](../admin/staff-recovery.md) as well.

Try email reset if you have a verified address and the board sends mail. If both recovery paths are unavailable, use the board's support contact.

For help getting a data copy, the operator needs to verify you independently, through a previously verified channel or agreed evidence. A public handle or new email address isn't enough. Keep your passwords, spare codes and authenticator secrets to yourself.

## Close your account

1. Open **Edit profile → Close account**. Choose **Download my data first** if you want to keep a copy. Ask for a content review before closing if a published post includes personal information you need removed.
2. Enter your exact member name and password, acknowledge the effect and choose **Permanently close account**. This works during read-only maintenance.

Closure ends all sessions and clears your sign-in details, private drafts and most profile and reading preferences. Your name stays reserved.

Published posts, photos and poll votes stay with their discussions. Other people keep their messages until expiry. Reports and encrypted backups follow their own retention schedules.

An owner needs a distinct active successor with a working authenticator before stepping down. After restoring an older snapshot, operators must [reapply closures while the board is offline](#restoring-a-snapshot-after-a-closure) and run expiry tasks before inviting readers back.

## Restoring a snapshot after a closure

Keep a private list of closures for as long as your backup policy requires. Record just the account number, reserved name and date.

A backup can bring an old login back. Leave the restored site and its jobs offline. Run `bin/board task security:reapply_account_closure` for each affected account. Check the number and name against your separate record. Stop if they don’t match.

Run the [expiry jobs](../server/operator.md#daily-jobs) and make a new backup before opening the board.
