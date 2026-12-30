# Bring your phpBB private messages over

If someone deleted their copy in phpBB, the move leaves it deleted. That’s the first thing I’d test. A sender can still have a message after everyone else deleted theirs, and clearing **Sentbox** leaves the recipient’s **Inbox** alone.

This works with phpBB 3.0 through 3.3. Start with a stopped copy and keep the original database and media backup. Follow the [private move steps](private-moves.md) and review any skipped copies before opening the new board.

## Try it with a few accounts

1. Send one test message with an individual **To** address and a **BCC** address. Send another to a named group. Let one person delete their copy.
2. After the move, sign in as the sender, the BCC recipient and an ordinary recipient. Check **Inbox**, **Sentbox** and the direct message link. Also try that link as a current group member who never received a copy.
3. Check unread messages, **Mark as important** and a message someone moved into a custom folder. These belong to each person’s copy. An empty custom folder can come over separately.

A group delivery comes from the original mailbox rows. Changing who’s in the group today won’t hand out old messages. Back in phpBB, current membership can affect who sees the BCC group name in the header. Hidden individual recipients stay hidden.

## What to check in the skipped items

Held, undelivered and recalled recipient copies stay out. A read message to yourself can be ambiguous if the only surviving copy is in **Inbox** or a custom folder. An unknown group or unavailable account can also leave a copy unresolved.

A return to phpBB can use one custom folder per copy. Check the [folder rules](private-moves.md#custom-mail-folders) if a copy lands back in its default folder. The return sends no new notifications. Bring along [private files and drafts](private-correspondence.md) through their separate options.
