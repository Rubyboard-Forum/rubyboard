# Install RubyBoard on Linux

You’ll need a hostname and an empty database. If you have Docker already, I’d just use [the Compose installer](container.md). It sets up PostgreSQL for you.

## Before you start

Use a private x86-64 Linux host with glibc. Install Ruby 3.3.14, Bundler 2.5.22, a C compiler, make and the libvips tools with JPEG and PNG support.

Run the forum under its own user. Give it write access to the extracted folder and a local place to store data. The filesystem needs hard links and directory locking.

## Give the board its own database

If you have a PostgreSQL connection URL, skip the commands here. Use an empty database with a non-superuser who can create objects in the `public` schema. On a remote database use `sslmode=verify-full`, a matching host name and a trusted root certificate.

Install `psql`, `pg_dump` and `pg_restore` from the same major version, at least as new as your server. PostgreSQL 18 works for this install.

On a new machine with local peer authentication, I’d call the Linux user and the database `rubyboard`. Have the PostgreSQL administrator run these once.

```sh
createuser --no-superuser --no-createdb --no-createrole rubyboard
createdb --owner=rubyboard rubyboard
psql --dbname=rubyboard --command='REVOKE ALL ON DATABASE rubyboard FROM PUBLIC'
```

As the Linux user `rubyboard`, run `psql -d rubyboard -c 'SELECT current_user, current_database()'`. Both should say `rubyboard`.

## Start the installer

From the extracted folder, in a private terminal, run

```sh
bin/install
```

1. Enter your hostname. Accept `~/.local/share/rubyboard/board` or give it a fresh absolute path without symlinks.
2. Choose PostgreSQL. At the hidden prompt press Enter for `postgresql:///rubyboard` or paste your own URL. You won’t see it as you type. SQLite is an option here too.
3. Pick six starter forums or an empty board. Check the choices and confirm. Keep the owner code to yourself.

```sh
bin/board status
bin/board serve
```

With a different data folder, put `--data /absolute/path` before each command, e.g. `bin/board --data "$HOME/boards/club" serve`.

## Claim the first account

Point your hostname at [an HTTPS proxy](production-runbook.md). Only the proxy should reach `127.0.0.1:3000`. Keep registration closed until you’ve claimed the board.

Open `/setup` on that hostname within 30 minutes. Enter the code, board name, owner name and a unique password. If the code expires before you claim the board, run `bin/board token`.

If you picked the starter forums, only staff can start topics in **Announcements**. Leave **Let members reply** checked if you want a discussion under each announcement.

Sign in, scan the authenticator code and save the recovery codes somewhere private.

## Who gets to register?

If you’ve already configured [outgoing mail](server/operator.md#outgoing-mail), the installer checks the email signup box for you. Untick it to keep registration closed while you [set up the forums](admin/forum-structure.md) and [check who can see them](admin/permissions.md). Without outgoing mail, registration starts closed.

Without outgoing mail, go to **Administration → Registration → No email · Admin approval**. You can ask a question when people join.

[Back up the board](server/backup.md) before you start changing things.
