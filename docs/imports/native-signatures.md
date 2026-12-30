# Keep a signature without making it public

RubyBoard shows up to 160 characters of the public signature on profiles and posts. A signature the old board kept hidden stays blank. After a verified claim, look in `profile.json` in **Get your data** for a separate, longer or hidden original.

In the profile editor, you can delete the private copy and leave the visible line as it is. Changing or clearing the public signature removes the original too. Closing the account removes both.

## Move through phpBB, MyBB or SMF

Set up [protected history](protected-history.md) before the test write and use the same key on the return read. There's no separate signature switch. Only supported public text goes into the destination profile. Without that archive, keep the input package for the original.

Check `signature` warnings by member ID. The private copy accepts nonempty UTF-8 up to 65,535 bytes without a NUL.

Public writes have stricter limits. Text with links, markup, mentions or smiley shortcuts can stay private, and the old forum's group, display and length settings still apply.

Open a profile and topic on the test board. Compare `signature` and `signature_display` on return. A changed signature or a reassigned account can prevent an older signature coming back. Keep the transfer private because its account records can contain readable signature text.
