# Keep your notepad and old staff notes separate

From the account menu, choose **My notepad**. It saves up to 65,535 UTF-8 bytes of plain text. Saving an empty page clears it. **Get your data** includes the current `notepad.txt`.

The notepad has no public page or administrator editor. A board operator with the server and its keys can access a private backup, so I'd keep passwords somewhere else.

## Moving from MyBB

Choose the two fields separately on the first private read. Both are off by default.

- `PRESERVE_NOTEPADS=yes` captures the member's own notepad. After verifying the account, they can edit it or download it.
- `PRESERVE_STAFF_NOTES=yes` captures the old staff notes. Those stay offline in RubyBoard and out of profile, member and moderator views.

Set up [protected history](protected-history.md) before the [private move](private-moves.md). Check `member_notepad` and `member_staff_note` with `inspect` and `compare-history`, and verify which account each note belongs to.

Only MyBB can also put these originals into live fields. Review their audience before choosing `RESTORE_NOTEPADS=yes` or `RESTORE_STAFF_NOTES=yes` for the write. The matching field must be empty and accept the text. A notepad over MyBB's 60,000-character editing limit stays encrypted.

A changed or cleared field can prevent the earlier copy coming back. Closing an account removes both RubyBoard records. Review old transfers and backups separately.
