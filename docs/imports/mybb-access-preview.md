# Check who could open a forum in MyBB

Choose a saved MyBB 1.8 forum and a source member in the owner’s access comparison. Try a guest from group 1 and a member with both primary and additional groups. The group displayed under someone’s name doesn’t decide their access.

- **View** checks the forum page itself. MyBB can list its name on the index even when someone can’t open it.
- **Read** looks at an ordinary published thread. A permission to read only your own threads produces a conditional result.
- **Create topic**, **Reply** and **Edit** cover normal posts. Edit has its own check and may differ from general read access.

MyBB uses the nearest complete rule for each group, then combines grants across groups. Look at the parent forums if you can’t see where a rule came from.

## When to check the original

Try the stopped copy if you see a password prompt, an inactive ancestor, a ban or an unknown posting limit. The comparison can tell you a password exists without knowing it. It doesn’t sign anyone in or look up their IP or email.

Review a staff account separately. This covers ordinary member permissions. Moderator overrides, thread-specific conditions, plugins and active sessions need the original application.
