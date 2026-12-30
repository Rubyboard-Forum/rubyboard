# Keep the old club calendar in a private archive

A calendar can have closed meetings as well as holidays. Check what you're allowed to keep before setting `PRESERVE_CALENDAR=yes` on the first [private read](private-moves.md) of a stopped SMF or MyBB copy.

The transfer contains readable private events, so keep it encrypted and away from the web root.

After importing, open **Administration → Import & export**, select the source's access review and open **Imported calendar**. Pick a saved calendar to check the totals and holiday pages. Event details stay private. The review shows event counts and does not create events, reminders or subscriptions.

## Bring back just the holidays

You can restore global holiday names and dates into a stopped SMF 2.0 or 2.1 board. Disable its calendar first and prepare [protected history](protected-history.md).

Pick one holiday catalog from `restore_candidates`, set `RESTORE_HOLIDAYS=yes` and `HOLIDAY_CATALOG`, and test the write. Review the counts and apply that exact approval.

Existing holidays stay in place. If there are conflicting names or invalid dates, check the skipped rows. An annual holiday keeps its month and day across SMF versions, including February 29. The full archive keeps private events and any unusable dates.

Leave the calendar disabled while you review the imported holidays and visibility settings. On a return read, use the same key and compare `calendar_record`. Keep the complete backup if you want to use the original events again.
