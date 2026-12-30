# Check that a moved post can still be edited in phpBB

If an imported post looks fine but phpBB thinks it changed while you were editing, check the destination post checksum. The move calculates it from the editable text phpBB expects, including the normalization its posting form does. It doesn’t reuse the old value.

Try an unchanged edit on a private destination. Pick a post with accented text, quotes or an inline attachment. A photo changes the text phpBB expects because the destination assigns it a new attachment position. The move updates the checksum alongside the photo tag.

On phpBB 3.0 and 3.1, some Unicode text gets the stock empty checksum when old and new normalizers may disagree. phpBB fills it on a later ordinary submission. A reduced schema without a checksum column needs no checksum write.

If you use a custom parser, try editing an imported post through that parser on the private copy too.
