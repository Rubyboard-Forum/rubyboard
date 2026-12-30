# Try the move in a real phpBB installation

Use a fresh, private phpBB copy with a new database prefix. Start with email off. Keep the transfer package and history key outside the web root. Bring over a few familiar topics so you have something to check.

1. Run the [private move](private-moves.md) trial first. Check that the trial leaves the board alone, a wrong approval is refused and the reviewed one works. Imported accounts start disabled and the imported forums start held.
2. Rebuild the forum and topic counts and the search index using phpBB’s own tools. Leave the stock welcome topic in place so you can see which counts came from the import.
3. Sign in as a test member and a moderator. Try the forum index, search, a second page of replies and a direct post link while the forums are held.
4. Set the destination forum permissions in phpBB. Check the public forum as a guest and the staff forum as a moderator. Try replying to a locked topic, then approve a pending reply in an open one.

phpBB can show board-wide totals to guests even while the imported posts are held. Keep the copy private if the counts matter too.

## Posted-topic markers

If `load_db_track` is on, the import adds one participation marker per registered author and topic. Anonymous posts add none. Log in as a test author and compare a topic they posted in with one they only read. Check `phpbb_participation` in the receipt if the marker is missing.

If tracking is on but the destination has no marker table, the write stops. If tracking is off, phpBB won’t have new markers to check.
