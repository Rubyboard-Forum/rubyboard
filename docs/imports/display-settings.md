# Check your clock, alerts and inbox after moving

Open **Edit profile** once you've claimed your account. Check the date example, language and clock. Pick a city for a clock that changes with daylight saving. An offset like `UTC+05:45` stays fixed.

If you're checking a test import, compare a winter and a summer date on both boards.

**Get your data** includes current choices in `profile.json`. The original settings appear under `imported_display` when available. They stay private and account closure clears them from RubyBoard.

## Decide which alerts and messages you want

Open **Alerts → Alert settings** to choose mentions, replies to followed topics and new topics in watched forums separately. An import never starts an email summary. See [earlier alerts](alert-history.md) for what you can read from the previous board.

Check **Accept private messages** in **Edit profile**. With it cleared, existing conversations stay readable and new incoming messages, including replies, stop. A package without an inbox choice leaves receipt off.

On a PHP destination, check `message_policy` warnings before enabling accounts. phpBB can't enforce individual message blocks. MyBB shares its ignore list between posts and mail.

## Find your quiet bits again

Look for your saved contacts, bookmarks and searches after claiming. Saving someone in your contacts is one-way. They get no invite or alert.

A private RubyBoard move can keep up to 20 named searches per member. Searches scoped to a forum stay out of the list and personal download while that forum is unavailable to you.

Before writing to a PHP destination, prepare [protected history](protected-history.md) to keep preferences the new forum can't represent. Compare the returned settings with the same key. Check clocks, hidden inboxes and subscriptions in the actual app before allowing mail or background jobs to run.
