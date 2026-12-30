# Move a SQLite board to PostgreSQL

You can keep your current posts, members, photos and links. The command copies them to a new directory and database. Leave the old board in place until you’ve checked the new one.

## Get ready

1. Stop the SQLite board and its jobs. Take a [backup](backup.md). Both copies need the same migrations, so [upgrade](upgrade.md) the source first if necessary and back it up again.
2. Prepare an empty PostgreSQL database and a non-superuser login with access to create objects in `public`. Install the [PostgreSQL tools](../first-board.md).
3. Use a private Bash terminal. Leave `DATABASE_URL` and `PRIMARY_DATABASE_URL` unset. Change both paths here. The destination directory must be new.

```bash
(
  read -r -s -p 'Destination PostgreSQL URI: ' RUBYBOARD_DATABASE_URL
  printf '\n'
  export RUBYBOARD_DATABASE_URL
  bin/board --database sqlite --data "$HOME/boards/club" move-to-postgresql "$HOME/boards/club-postgresql"
)
```

It checks the copied rows and rebuilds search. Your hostname and Rails key come with you, as does `keys/smtp` if you have one. Save the new backup key and the old pair separately.

## Check the new board

Start it privately with delivery and scheduled jobs off. Registration and accounts have been copied too. Check the owner login, a couple of old photos, search and a private forum. Try that forum signed out as well.

Back up the PostgreSQL board and restore it into another empty database. Once you’re happy with it, point your service and jobs at the new data directory. Run only one copy. Any new replies on it will be missing from the old board.
