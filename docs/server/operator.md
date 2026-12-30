# Keeping a board running

The first command I use when something looks off is `bin/board status`. It’s easy to be in the right folder, looking at the wrong board.

Run these from the release directory as the same user as the service. Use its hostname, data folder and environment. For [Docker](../container.md) use the project helper.

## Daily jobs

Run the first command every five minutes if you’ve set up mail. Run the other three daily. Don’t start a second copy of a job that’s still running.

```sh
bin/board task alerts:deliver
bin/board task reports:purge_evidence
bin/board task messages:purge_expired
bin/board task chat:purge
```

Take a [daily backup](backup.md) and check it made it off the server. Keep an eye on free disk space, failed jobs, recent reports and the last successful backup. `/up` checks the app and its database. It won’t tell you if a member got their email.

## Outgoing mail

You can leave this out if you [register people without email](../admin/accounts.md). Invitations, email verification and notification emails need a working relay.

Use a relay with a valid certificate, STARTTLS on port 587 and AUTH PLAIN. Replace the three example values. Use the same settings for the web process and scheduled tasks.

```sh
export RUBYBOARD_SMTP_HOST=smtp.example.test
export RUBYBOARD_SMTP_USER=board
export RUBYBOARD_MAIL_FROM=board@example.test
```

After installation, as the board user, put the relay password in `keys/smtp`. This example copies it from a protected file into a **new** file in the board's data directory. Set `RUBYBOARD_DATA` to the installed board first.

```sh
ruby -e 'File.open(ARGV.fetch(0), "wx", 0600) { |io| io.write(STDIN.read.strip) }' "$RUBYBOARD_DATA/keys/smtp" < /secure/path/smtp-password
```

Restart the service. If `bin/board status` shows `mail_enabled`, send an invitation to an address you control and check that it arrives. Check password resets and unsubscribing too.

## Set a limit

`RUBYBOARD_MEDIA_MIB=2048` gives the board 2,048 MiB for media. `RUBYBOARD_MAIL_LIMIT=2000` allows 2,000 recipient attempts per UTC month. At 1,800, notifications pause so there’s still room for account mail.

[Updating the board](upgrade.md) · [Moving from SQLite](switch-databases.md) · [Troubleshooting](../troubleshooting.md)
