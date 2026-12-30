# Keep the help pages you wrote in MyBB

Back up the database and application files, including language packs. MyBB can show help from a language file even when the database has different wording. On a stopped MyBB 1.8 copy set `PRESERVE_HELP=yes` for the [private read](private-moves.md).

In RubyBoard open **Administration → Import & export**, choose the source’s access review and open **Imported MyBB help**. Find a document by its original ID, then follow its section link. For an entry marked **Language pack**, compare it with the old board in that language.

## Put a copy in MyBB for review

Use the [outgoing move](private-moves.md#from-rubyboard-to-a-php-board) on a separate stopped copy. Choose **Help sections and pages** and a saved catalog.

On the command line the corresponding setting is `RESTORE_HELP=yes` with `HELP_CATALOG` set to the selected ID. This is part of the full move and can’t append to one you already finished.

MyBB needs the stock InnoDB help tables without custom triggers. Only eligible plain custom entries can be added, and all new copies start disabled. Stock IDs stay reserved.

Language-pack entries, markup and conflicting sections stay in the private archive. MyBB staff with help management access can still see disabled text.

Review both pages and sections under **Configuration → Help Documents**. Try a direct document link and help search while signed out before opening the copy. Keep the protected archive and original application files for anything you need to copy back by hand.
