# Back up the original PHP forum

Make this copy before [moving a board](private-moves.md). It keeps the original database and application files, including settings, extensions and old attachments. For a RubyBoard source use [RubyBoard backup](../server/backup.md).

Stop traffic, outgoing mail and jobs. Use a private local clone with one dedicated MariaDB database. `bin/forum-backup` dumps the whole database and ignores `PREFIX`. Take a separate backup of external storage, uploads outside the site tree, file ownership, grants and service configuration. The command refuses symlinks and special files.

## Make and unpack a copy

Use Ruby 3.3, the MariaDB client tools including `mariadb-dump`, and GnuPG 2.4. Choose fresh paths on encrypted storage with room for the original, a plain SQL copy, a temporary tar and the archive. Give the database reader access to all data, triggers, events and routines.

```sh
umask 077
install -d -m 700 /srv/private/keys /srv/private/archives
export BACKUP_KEY_FILE=/srv/private/keys/club-december
(set -C && openssl rand -hex 48 > "$BACKUP_KEY_FILE") || exit 1
export OFFLINE_COPY=yes MEDIA_ROOT=/srv/private/club-clone
export DB_SOCKET=/run/mysqld/mysqld.sock DB_NAME=club_clone DB_USER=club_reader
export DB_PASSWORD_FILE=/srv/private/reader-password
bin/forum-backup create /srv/private/archives/club.gpg
bin/forum-backup unpack /srv/private/archives/club.gpg /srv/private/archives/recovered
```

Omit `DB_PASSWORD_FILE` for socket authentication. Keep the backup key separately and never replace it. If you have a protected `rubyboard_history` table, keep its [separate key](protected-history.md) too.

## Make sure you can restore it

The unpacker verifies the archive and writes `database.sql` and `site/` without running the SQL. Use only a backup you trust. Compare the files, load the dump into an empty isolated database and point the recovered application at that database. Check sign-in, permissions and a few images before relying on the backup.

Review the working disk for private temporary files if an operation stops halfway. Before bringing a restored site online, invalidate old sessions and check outbound jobs.
