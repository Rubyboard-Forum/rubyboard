# Save old forum settings for later

Keep a private copy if you need to look back at old forum options, group requests or word lists. The archive leaves them inactive. For example, a saved membership request doesn't add anyone to a group.

In **Administration → Import & export → Migration field guide**, choose your profile and look under **Limited transfer** and **Excluded**. Search by table or column. The guide shows example installations. Keep a [full backup](native-backup.md) for your exact database, extensions and files.

## Choose what you actually need

On the first stopped [private read](private-moves.md), set `PRESERVE_COMMUNITY=yes` and use a separate [history key](protected-history.md). Set `PRESERVE_CONFIGURATION=yes` too if you need the available configuration archive. The two choices are independent.

Check `community_history` counts against the source. phpBB can keep word lists and forum options, MyBB can keep announcements and group requests, and SMF can keep board layout and poll settings.

Additional settings depend on the source profile. Each recorded item can use up to 600 KiB of encoded JSON.

Leave fresh capture off on the return read and use the same key to compare both copies.

The offline review writes readable material, including possible staff notes and templates. Keep it on private encrypted storage and remove it when finished. Treat any copied template, expression or code as text.

These records have no automatic expiry. Review current permissions separately. For a useful old word or name rule, [copy it into Spam protection](imported-spam-rules.md) and decide whether to enable it.
