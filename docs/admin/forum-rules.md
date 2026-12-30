# Put the forum rules where people need them

Open **Administration → Forum rules** as an owner and choose a forum. Add a heading if you like, then enter plain text or one HTTP or HTTPS address.

Pick where to show it. **Forum** puts it above the topics. **Forum and editor** is handy when the rule matters as someone starts typing.

**Inline** also shows the rules in topics. **Separate page** provides a link to a page on your board. **External link** points readers off site, where the destination controls access. Use plain wording and keep anything sensitive on a forum with the [right permissions](permissions.md).

Save a draft, check it and its audience, then confirm and publish. Try the result as a guest, a member with access and one without.

**Withdraw** takes the public version down and keeps any separate draft and source fields. **Clear** deletes the rule, draft and original on this board. Keep any backup copies private.

## Review rules from an old board

During a [private move](../imports/private-moves.md) from phpBB 3.0–3.3 or MyBB 1.8, set `PRESERVE_FORUM_RULES=yes` to bring native rules into private review. Use **Forum rules** to inspect the originals and publish the wording you want. New imports start hidden.

For a return move, keep rules in [protected history](../imports/protected-history.md) until you've reviewed every presentation. `RESTORE_FORUM_RULES=yes` installs compatible versions on the held forums during the trial and the approved write.

On MyBB, check the direct rules URL for each audience. Denying thread reading alone can still leave that page visible.
