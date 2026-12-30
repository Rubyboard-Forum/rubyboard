# Move the photos, avatars and attachments

Start with a stopped copy of the old forum. Back up its database and upload folders together, then set `MEDIA_ROOT` to the copy's absolute installation path.

The importer follows the old board's configured media folders. Missing files, symlinks and paths outside the copy go in the issue report.

## Check what comes over

Supported JPEGs and PNGs become photos or avatars. Other files up to 16 MiB, including GIFs and images the decoder rejects, go on hold.

Extra photos past four on one post or the author's 20 MiB photo allowance also go into file review. The board-wide storage limit still applies.

Check inline photos in the topic. Open **Administration → Import & export** to review each held file. Files recognised as active or executable stay held.

A release lets readers with access to the post download the file. **Return to hold** stops future downloads. Use **Discard held file** to remove a held file and record a reason.

## Decide what to keep before the first read

- `PRESERVE_POST_FILES=yes` keeps supported names, comments and upload dates, and retains held files on published posts. A PHP board keeps held files in [encrypted history](protected-history.md). Review them again before release on return.
- `PRESERVE_HIDDEN_FILES=yes` keeps eligible files from pending or removed posts in encrypted history. Those files stay out of public topics and the file queue.
- `PRESERVE_IMAGE_ORIGINALS=yes` keeps eligible JPEG or PNG originals up to 5 MiB. I'd only turn it on for a reason. The extra bytes count toward board storage and can include camera and location details.

Use the same choices on the read, test import, approved import and return read. Encrypt the transfer, keep the history key separate and check the returned files against the originals. Review `file_downloads` and `source_files` with `bin/forum-move compare-content`.

If you're moving back to a PHP board, check that a guest and a restricted member can't open the files directly. The old board has its own download rules. See [photos inside posts](../members/inline-photos.md) and [attachments in private messages](private-correspondence.md) for those cases.
