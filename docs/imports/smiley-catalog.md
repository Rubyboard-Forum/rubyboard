# Save your old SMF smiley list

In **Administration → Import & export → Move a whole forum**, choose SMF 2.0 or 2.1 and select **Original SMF smiley list**. If you have the actual images and permission to keep them, select **Smileys and post icons** too.

The list saves codes, descriptions and filenames. A filename can survive even if the picture is missing. In SMF 2.1 a code can point to different pictures in different sets. In SMF 2.0 the filename lives on the smiley’s own entry.

## Look up a code after the move

Choose **Original SMF smiley list** in the import review. **Download the complete list** saves the whole selected copy as JSON Lines, including entries outside the current filter. Use `fields.id_smiley` to match definitions with files. Keep the download private.

The list won’t replace any images or change the editor. Look in the [artwork review](forum-artwork.md) if you want to inspect and publish a picture. Use [protected history](protected-history.md) to save the complete list on another board, then compare it again with the original copy.
