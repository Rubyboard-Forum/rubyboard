# Save private profile fields from SMF

The [private move](private-moves.md) keeps eligible custom field values from SMF 2.0 and 2.1, including their original encoding. Values stay out of public RubyBoard profiles. A member can get safe values they could see themselves. Administrator-only, inactive and unclear values stay in the archive.

## Check the destination definition before putting anything back

Set `RESTORE_PROFILE_FIELDS=yes` on a stopped SMF copy. You need the matching private field definition already installed. Use privacy level 2 for the owner and administrators, or 3 for administrators only. Turn off post, registration, list and search display. Check the saved post-display settings too.

Stock plain text and exact choices may qualify. BBCode rendering, email masks, custom regular expressions and unsafe HTML or entities leave the value archived. If the member already has a value, the move leaves it alone.

Before opening the destination, clear stale caches. Check a direct profile link as an unrelated member, then sign in as the owner. An owner-visible value should be visible there, while an administrator-only value should stay hidden from that owner.
