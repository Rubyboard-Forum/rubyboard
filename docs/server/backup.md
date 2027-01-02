# Back up your forum and get it back

The little `.rbs` file is only half the job. You’ll also need the two keys that went with it. If the machine disappears tomorrow, can you still get to all three?

Keep `keys/rails` and `keys/backup` together in an encrypted vault, separate from the backups. Label them with the board and date. Save the matching release, lockfile, service settings, proxy config and credentials too.

## Take a copy

Using Docker? Follow [the Compose backup steps](../container.md#check-the-board-and-make-a-backup).

For a regular Linux installation, pause the web service and jobs so photos and posts stay in step. Run this from the installed release as the board user. Replace both example values with your own.

```sh
export RUBYBOARD_HOST=forum.example.test
export RUBYBOARD_DATA="$HOME/boards/club"
bin/board backup
```

The command prints the full path under `backups/`. The archive includes the database and regular files under `files/`. It contains private messages. Keys, connection settings, logs and other backups stay out.

Copy it off the machine. Compare the SHA-256 at each end. Take one daily and another before upgrading.

## Restore it somewhere private

Use the release and `Gemfile.lock` that created the backup. Leave the live board alone. On a replacement host, point `RUBYBOARD_DATA` at a private folder containing the original `keys/rails` and `keys/backup`. The board user must own the folder and keys. Use mode 0700 on the directories and 0600 on both files. Set `RUBYBOARD_HOST` to the forum hostname.

For **PostgreSQL**, prepare a separate empty database with its own non-superuser login. In Bash set `snapshot` to the full path of your backup, for example `snapshot="$HOME/safe/club.rbs"`. Choose a new destination directory.

```bash
(
  read -r -s -p 'Restore PostgreSQL URI: ' RUBYBOARD_DATABASE_URL
  printf '\n'
  export RUBYBOARD_DATABASE_URL
  bin/board --database postgresql restore "$snapshot" "$HOME/boards/club-recovery"
)
```

For **SQLite**, enter the backup path when prompted.

```sh
printf 'Snapshot path: '
read -r snapshot
bin/board restore "$snapshot" "$HOME/boards/club-recovery"
```

## Before you switch

1. Point `RUBYBOARD_DATA` at the restored directory. Keep outgoing mail off. Start the copy privately.
2. Sign in as an existing owner with your password and authenticator. Old sessions are gone and registration starts closed.
3. Open an old topic and a photo. Try a restricted file as both a guest and a member who should have access.
4. Save the new backup key and the Rails key. Keep the older pair for older backups.

If you’ve closed accounts since taking the snapshot, check [what needs removing again](../members/account-lifecycle.md) before you let anyone back in.
