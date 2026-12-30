# Check which member settings came along

Start with a fresh [private read](private-moves.md) on a stopped copy. Old packages can only return what they captured. The files may contain readable alternate addresses, birthdays or away messages. Keep the directory and backups private.

phpBB can bring a member's choices for images, signatures and avatars. MyBB can also bring their video preference. Stock SMF member rows don't have those media switches. RubyBoard lets members change the four [reading choices](../members/reading.md#make-the-board-easier-to-read) after claiming an account.

Original scores, themes, activity and other saved fields stay private for review or a later move. A personal ZIP includes the current reading choices. Account closure removes the protected member record.

## Try it with two readers

Have two eligible test members open the same photo topic. On one account, hide photos and check the link and print view. The other member should still see the photo. A video with the player turned off should stay available as a link.

Check **Standing review required** in the imported accounts list before issuing claim codes. A held account needs a decision on the old board and a fresh snapshot. See [why a claim can be held](account-standing.md).

For a PHP destination, set up [protected history](protected-history.md) before the test write. Only supported reading switches on new disabled accounts are applied. Review `account_fields` and `member_evidence` warnings, then compare a fresh export with the same key. Check the actual screens too.
