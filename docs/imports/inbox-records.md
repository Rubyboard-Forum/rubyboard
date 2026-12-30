# Look up your old inbox rules

After claiming your account, open **Private messages → Earlier inbox settings**. You can read your own saved rule or pending buddy request. The old rule stays inactive and no request is sent. **Get your data** includes the original strings.

Numbers in a rule still refer to the old board. If you're trying to work out who a sender was, use its old account list. To discard an entry, tick the confirmation box and choose **Remove copy**. Account closure also removes requests involving that member.

## Carry over the old rules

On the first stopped [private read](private-moves.md), choose **Inbox rules** or **Pending buddy requests**, or set `PRESERVE_INBOX_RECORDS=yes`. phpBB and SMF can supply rules. MyBB can supply pending buddy requests when both people are included.

Check the `inbox_records` totals. Rules can contain subjects, names or parts of letters, so protect the readable transfer. A PHP destination needs [protected history](protected-history.md) for these records. On return, use the existing key with fresh capture off if you only want the saved archive.

A changed or excluded owner or request recipient can keep the copy offline.

On a stopped PHP board, use `forget-inbox` with `INBOX_MEMBER` set to the destination member number from the receipt. Review the count and confirm with its digest. Live inbox settings and earlier backups need their own cleanup.
