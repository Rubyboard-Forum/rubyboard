# Save the old board's statistics

SMF can bring over daily hits, topics, posts, signups and peak visitors. MyBB can bring dated snapshots of total members, threads and posts. I'd compare a few MyBB snapshots side by side. Adding the totals together counts the same people and posts again.

## Capture and download a copy

Open **Administration → Import & export → Move a whole forum**. Pick the incoming SMF or MyBB route and use **Show steps → Forum statistics → Update checklist**.

**Save checklist as text** gives you the command with `PRESERVE_ACTIVITY=yes`. Run it on a stopped copy during the first [private read](private-moves.md).

After import, open **Review access by source**, pick the source and choose **Imported statistics**. Owners can use **Compare saved copies** when there are several catalogs. **Download CSV** saves the selected catalog. Keep it private and tell your spreadsheet to read original SMF dates as text.

## Return figures to the old app

[Protected history](protected-history.md) can keep the archive without changing the destination's live counters.

If you want it in the old app, choose one `ACTIVITY_CATALOG` and set `RESTORE_ACTIVITY=yes` before testing the whole write. SMF accepts compatible daily rows and MyBB accepts its own totals. There is no conversion between them.

Existing rows stay as they are. Eligible rows must be older than yesterday in UTC and fit a compatible InnoDB table. Invalid dates and zero timestamps stay in the archive.

If the UTC date, catalog or settings change, review a fresh test before applying it. Check the report's visibility in the app before reopening.
