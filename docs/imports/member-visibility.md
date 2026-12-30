# See your earlier privacy choices

After a verified claim, open **Edit profile → Earlier privacy choices** to see how the old forum handled your online status and, where available, email visibility.

Your RubyBoard online status starts hidden. You can choose a new setting separately. The saved choices never publish the old address or count as consent to contact you.

**Get your data** includes the earlier settings in `profile.json`. Use the profile option to delete the saved choices if you no longer want them. Closing the account removes them too.

## Keep the switches during a move

On a stopped copy, set up [protected history](protected-history.md) and opt in with `PRESERVE_VISIBILITY=yes` on the first private read. Check the `member_visibility` count.

phpBB and MyBB can supply online and email switches. SMF supplies online visibility only. These were account preferences, so the old board's permissions may have limited what someone could actually see.

Use the same key when writing to a prepared PHP forum and reading it back. Leave the capture switch unset on the return read to compare the archived choices.

The saved switches stay encrypted and disabled accounts stay private. A changed account or conflicting settings can prevent recovery.

On a stopped PHP board, [remove saved profile originals](member-evidence.md#remove-a-saved-copy) to clear these alongside the member's other archived profile fields.
