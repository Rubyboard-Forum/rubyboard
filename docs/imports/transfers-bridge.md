# Move just the discussions

The [import screen](../members/transfers.md) takes a text file. If your old forum is running phpBB, MyBB or SMF, here’s how to make one.

## Get the file

Work on a stopped copy with mail and jobs off. Use a read-only account on the MySQL or MariaDB copy. From the RubyBoard directory with Ruby 3.3, outside Bundler, run

```sh
gem install trilogy -v 2.13.3
install -d -m 700 "$PWD/storage/transfers"
export DB_SOCKET=/run/mysqld/mysqld.sock
export DB_USER=forum_reader DB_NAME=forum_clone
FORUMS=2,5 bin/forum-bridge read phpbb33 "$PWD/storage/transfers/club.jsonl"
```

That takes just forums 2 and 5. **Leave out `FORUMS` and it reads private forums too.** Replace `phpbb33` with [the right profile for your board](private-moves.md). For discussions only, there’s also `smf11`.

Change `PREFIX` if you used a different table prefix. Without socket authentication, point `DB_PASSWORD_FILE` to a private password file owned by you with mode 0600. Keep the export outside the web root and transfer it privately.

## Bring it into RubyBoard

Finish setting up the owner first. [Preview your import](../members/transfers.md#move-discussions-on-a-private-copy) in the admin panel. For a larger file on an installed board, use

```sh
export FILE="$PWD/storage/transfers/club.jsonl" SOURCE=club
bin/board task board:import
```

That rolls back the changes. Check the names and totals. To go ahead, repeat the command with `APPLY=REVIEWED_DIGEST` in front, using the value you just checked. Keep the same source name if you retry.

## Put RubyBoard discussions on another forum

Choose **Download discussions**. It only includes discussions guests can see. On a private copy of the destination create one empty private forum per source forum. On MyBB, turn off both HTML and MyCode.

Stop the destination. Use its database settings and a user with select, insert and update rights. Check all three target tables use InnoDB. This example moves forum 2 to 7, and 5 to 9, on SMF 2.1.

```sh
export OFFLINE_COPY=yes MAP=2:7,5:9
bin/forum-bridge write smf21 "$PWD/storage/transfers/out.jsonl"
```

Check the result and repeat with the printed `APPLY` value to keep the changes. Rebuild search and counts. Check the forum permissions and a few topics as a guest and a member. Restore the backup if you need to undo a confirmed import.
