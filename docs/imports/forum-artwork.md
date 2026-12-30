# Move smileys and little post icons

Set `MEDIA_ROOT` to the real folder of your stopped forum copy. Run the [private read](private-moves.md) with `PRESERVE_ARTWORK=yes`. Check the artwork warnings, especially missing SMF pack assignments. A file with the right name can still belong to a different shortcut.

Each GIF, JPEG or PNG can be up to 192 pixels on either side and 256 KiB. The transfer holds up to 4,096 pictures, including alternate sets, and 64 MiB total. Keep the original files private and check that you have permission to publish them.

## Choose what members can use

Open **Administration → Import & export**, pick the import and choose **Smileys and post icons**. Everything starts hidden. Preview a picture, check where it's used, then show it if you want it on the board.

Approved named shortcuts such as `:rain:` can appear under **Board** in the editor. Built-in shortcuts keep their meaning.

A forum-only icon requires access to its forum, and a picture can render in posts even if you've kept it out of the picker. RubyBoard serves a freshly encoded still PNG.

## Going back to the old forum

Set `RESTORE_ARTWORK=yes` and `PRESERVE_ARTWORK=yes` for the test and approved write if you want to install the pictures. Review the whole package first, since that can publish pictures you left hidden. [Protected history](protected-history.md) can retain the original files and settings for the return read.

Clear or rebuild the destination's caches and try the picker and a real topic. SMF uses one icon for the topic and its first message, so check both when they came from different icons. Compare the returned artwork and [SMF shortcut list](smiley-catalog.md) separately.
