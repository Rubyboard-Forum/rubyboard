# Update RubyBoard

I’d try this on a copy first. A backup you’ve never opened is a fairly bad place to start an upgrade.

1. Pause posts and scheduled jobs. Stop the board. With the **old release**, [back it up](backup.md) and save its keys, source and `Gemfile.lock`.
2. Restore that backup to a private directory with the old release. Use an empty, separate database for PostgreSQL. Keep mail off.
3. Install the new release and its locked dependencies in another folder. Point `RUBYBOARD_DATA` at the **copy**.

```sh
bin/board upgrade
bin/board status
```

Coming from alpha.2? PostgreSQL rebuilds the search indexes during this upgrade. Time it on the copy and leave enough free space for the rebuild.

Bring over any server add-ons you installed yourself. Use the same `RUBYBOARD_ADDONS` list on every process. Keep a private copy of the exact plugin versions alongside your backup.

Start the copy privately. Try a login, an old reply, a private attachment and a search. Check your theme and plugins. Try the attachment signed out too. Existing forums keep their permissions, including Announcements.

## Updating the actual board

Stop the old board and its jobs again if you restarted them. Take a fresh backup with the old release. Check the paths, switch to the new release and run the same commands on the intended installation. Start the board and jobs only after your checks pass.

If an upgrade stops, keep that copy offline. Restore the last pre-upgrade backup **with its original release and keys**. The safety copy made by the new version uses its own lockfile. Don’t rely on it for going back.

Any posts made after the backup will be missing from a restored copy.
