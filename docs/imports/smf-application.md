# Get a moved SMF 2.1.8 board ready to check

Try the move on a fresh stopped SMF 2.1.8 copy with its own local database. Keep the packages and history key outside the web root. Use test accounts and keep the copy closed during maintenance.

## Fix counts and search while the board is held

In **Maintenance → Forum Maintenance → Routine**, run **Analyze and fix any errors**. Review the repairs before applying them. The repair can add the cached subject entries used by stock search.

Then run **Recount all forum totals and statistics**. Under **Members**, run **Recount all members’ post counts**. Open **Configuration → Search → Search Method**, choose **Create custom index**, then select the new index and save.

## Try it signed out and signed in

Open a direct topic link and try a search with the forums still held. Give the public forum its reviewed access using SMF’s board editor and leave the staff forum held. Check guest, regular member and administrator access after that change.

Search for one current subject and one distinctive bit of a removed post. The current text should follow your new permissions. The removed text stays in [protected history](smf-history.md). Give searches a moment between requests if SMF’s flood control gets in the way.
