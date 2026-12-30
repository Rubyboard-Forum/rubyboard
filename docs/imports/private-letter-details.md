# Keep a letter's earlier details private

A [private move](private-moves.md) can retain an earlier sender spelling from SMF, icon or smiley choices from MyBB, or phpBB edit and formatting details. RubyBoard encrypts these with the letter.

They stay out of conversations, notifications and personal downloads. An old edit record can't recreate earlier text.

Prepare [protected history](protected-history.md) before the test write to a PHP board. Keep the key separately and use it again on the return read. No extra switch is needed to keep these details inactive. Check `mail_details` warnings and keep the readable transfer encrypted.

## If you want to keep smileys enabled

Set `RESTORE_MAIL_SMILEYS=yes` for the test and approved write to phpBB 3.x or MyBB 1.8. The archive and key are required. The letter needs an exact saved setting. On MyBB the value zero means enabled.

Only the smiley switch is applied. Existing escaped message text, recipient access and the other original formatting details stay as they were.

Try an example in the destination's inbox. phpBB's imported text doesn't gain earlier smiley markup, and MyBB uses its own catalog at display time.

Compare `letter`, `mail_details` and `mail_thread` after reading it back. A changed letter, account or set of surviving copies can affect what comes back. Expired records follow the letter's deadline and can be removed with [offline cleanup](protected-history.md).
