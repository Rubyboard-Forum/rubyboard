# Keep custom profile fields from phpBB

On a private copy of phpBB 3.0 through 3.3, the move can save supported custom fields as protected records. Keep the original encrypted backup. The old values don’t appear on the new public profiles.

A member’s personal download can include an active stock field they could see in their own **User Control Panel**, if the definition, storage and their language all check out.

An inactive, staff-only or unknown field stays in the archive. A public label alone doesn’t decide this.

## Put a value back on a phpBB copy

Set `RESTORE_PROFILE_FIELDS=yes` when you try the [return on a stopped copy](private-moves.md#from-rubyboard-to-a-php-board). phpBB must already have the matching definition, including its labels, choices, privacy settings and storage. The move never creates a field or changes its visibility.

It can only write literal text to identical inactive stock string or text fields on mapped inactive accounts. A different existing value wins. Numbers, dates and choices stay archived, as do links, contact-like text, markup and values the destination can’t store.

I’d try one plain hidden field first and check it in the offline copy. A definition that looks identical on screen can store things differently between 3.0 and later releases.
