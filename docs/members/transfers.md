# Download your writing or move forum discussions

For your own data, open **Edit profile → Get your data**, choose whether to include previous versions of your post text, confirm your password and select **Download my ZIP**. It works during read-only maintenance and on accounts without email. Download it before [closing your account](account-lifecycle.md).

Extract the whole ZIP and open **index.html**. It works offline. Keep the numbered pages and their folders together.

**My writing.txt** is handy when you're trying to find a passage with one search. **Start here.txt** explains the other files, and `data.jsonl` is there for scripts or a closer look.

The copy includes your readable posts, retained messages, drafts, saved searches and other personal records you can still access. Files on hold, expired items and other people's private records stay private.

The ZIP is unencrypted. Store it where you'd put a private inbox and scan any released attachments before opening them.

## Move discussions on a private copy

For a whole board with accounts, permissions, files and mail, use [the private move](../imports/private-moves.md). The web importer handles discussion text. Work on an isolated copy with a verified backup and outbound mail off.

1. Prepare a discussion JSONL with [the command-line bridge](../imports/transfers-bridge.md). In **Administration → Import & export**, give the source a short unique name and choose **Preview import**. Check names and counts. Keep any private source file outside the web root and transfer it privately.
2. Within 15 minutes, confirm the same file with your owner password and choose **Import into private forums**. The web form accepts up to 5 MB and 2,000 records. Use the command-line route for a larger file. Restore the backup to undo a confirmed import.
3. Rebuild access, then check as owner, ordinary member and guest. For an outward text move, **Download discussions** exports guest-readable topics. Try writing them into empty private forums on the destination copy before applying anything.
