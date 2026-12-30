# Move a discussion from Simple Machines Forum

Use `smf11` for SMF 1.1, `smf20` for 2.0 or `smf21` for 2.1. The [discussion transfer](../members/transfers.md) reads boards, topics and message text over a local MySQL or MariaDB socket. Set `PREFIX` if yours isn’t `smf_`. On the way back, create the empty discussion boards first.

If you also want accounts, private mail or files, use a [private board move](private-moves.md) on SMF 2.0 or 2.1. The discussion-only transfer keeps names as guest labels on return and leaves account rights and media alone.

## A couple of things to check on an older copy

Stop the copy before reading it. Old installers use MyISAM, so a transaction alone won’t give you a consistent snapshot while people are posting.

On an offline destination check that the boards, topics and messages tables use InnoDB. Test a post with accents or emoji to catch old character-set limits.

A configured recycle board can stay in the forum tree without bringing its posts back, even if recycling is now off. Look for its retained [staff archive](smf-history.md) separately.

On SMF 2.1.8, [repair the cache, recount and rebuild search](smf-application.md) on the held copy before checking access.
