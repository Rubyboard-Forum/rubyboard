# Move reply links, edit locks and post counts

Use **Reply** beside a particular post to link the new reply back to it. Quoting works separately. If the parent disappears while a reply is waiting for approval, the reply can still be published on its own.

An individual edit lock stops the author editing, removing or changing photos on that post. Staff keep their usual permissions.

The count flag affects the member's total and automatic rank. It leaves the topic length and search results alone. A hidden signature stays hidden for everyone.

## Check the destination

- **phpBB** has individual edit and post-count flags. Its usual moderator permissions still apply.
- **MyBB** can keep a reply parent from the same published topic and forum. A reply with no parent stays that way.
- Stock **SMF** has no matching fields for these controls. If the destination can't enforce a lock, check permissions before reopening.

The bridge writes signature display as off for supported phpBB and MyBB posts. The saved choice can return to RubyBoard through [protected history](protected-history.md).

On a [private move](private-moves.md), compare `post_control` and `post_reply`. Open a locked post as its author. Follow a reply link as a reader. A removed, moved or reused parent may leave the reply unlinked. Later settings take precedence for any fields somebody changed there.
