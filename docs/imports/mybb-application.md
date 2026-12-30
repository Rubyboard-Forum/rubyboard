# Check your move in MyBB itself

Use a fresh MyBB 1.8 copy on a local database socket with a new table prefix. Disable outbound mail and jobs. Keep the package and history key outside the web root.

After the [private move](private-moves.md#from-rubyboard-to-a-php-board), open a held forum, a direct thread link and search.

Try the same checks as a guest, an ordinary member and a moderator after setting permissions. Refresh the forum, group and permission caches before making a decision about who can see what.

## Leave the old poll totals alone

Rebuild the thread, forum, user and PM counts. Imported forums have the MyBB post and thread count flags set where available, so authors keep their counts.

**Rebuild Poll Counters** is a separate job. It can replace an old poll’s saved totals with the smaller number of surviving voter rows.

MyBB’s board-wide totals can include approved posts from private forums. Check titles, direct links and search too. On the way back out, compare the protected staff records and check they’re absent from the live **Moderator Logs** and **Report Center**.
