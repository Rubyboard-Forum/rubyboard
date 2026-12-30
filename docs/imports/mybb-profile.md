# Keep the custom profile fields from MyBB

The [private move](private-moves.md) can keep nonempty MyBB 1.8 custom profile values as they were stored. They stay out of public RubyBoard profiles.

A member can get their own value in a personal download only when the old **User Control Panel** rules, post count and saved field settings establish that access.

## Try one private field first

Use `RESTORE_PROFILE_FIELDS=yes` on a stopped MyBB destination. The field has to exist at the same ID with the exact same definition. A matching name on screen isn’t enough.

Check the profile and postbit display separately, and turn off rendering for HTML, MyCode, smileys, images and video.

The field must have no viewable groups, and the saved value has to fit the actual column. For a choice field it has to match the defined choices.

Values with unsafe markup, contact-like text or unsupported validation stay archived. If the destination already has a different value, it stays as-is.

Check the saved MyBB profile field cache too. A stale public definition blocks the write, and the importer can only inspect the database cache. Rebuild any external or file caches yourself before opening the copy.
