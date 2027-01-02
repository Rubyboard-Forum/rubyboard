# Install RubyBoard with Docker

You can have the board and PostgreSQL running with two commands. The first one only checks your setup.

Use a private x86-64 Linux machine with Docker Engine and Compose v2 with `up --wait`. Open a terminal in the folder you extracted. Choose a new project name and replace `forum.example.test` with your hostname.

```bash
bin/install-docker --host forum.example.test --project clubboard --check
bin/install-docker --host forum.example.test --project clubboard
```

The installer builds from the source you downloaded. It sets up PostgreSQL 17 on a private socket. Add `--database sqlite` to both commands if you’d prefer SQLite.

Keep the setup code private. Anyone with it can claim your board.

## Get to the first post

1. Point DNS at your server. Put an [HTTPS proxy](production-runbook.md) in front of `127.0.0.1:3418`. The nginx example uses port 3000, so change the upstream port to **3418** for Docker.
2. Visit `https://YOUR-HOST/setup` within 30 minutes. Choose the board and owner names, sign in, set up your authenticator and save the recovery codes.
3. Go to [Administration](admin/forum-structure.md) to name your forums. If you set up outgoing mail before claiming the board, the installer offers verified email signup. Otherwise registration starts closed. You can run a board [without email](admin/accounts.md).

### A small Caddy example

If Caddy runs on the same host as Docker, put this in its Caddyfile. Change the first line to your actual domain. Keep ports 80 and 443 open and leave 3418 on the loopback address.

```caddyfile
forum.example.test {
    reverse_proxy 127.0.0.1:3418 {
        header_up X-Forwarded-Port 443
        header_up -Forwarded
        header_up -X-Forwarded-Ssl
        header_up -X-Forwarded-Scheme
        header_up -Client-IP
    }
}
```

Check the configuration before you reload Caddy. Once DNS points here, open `https://forum.example.test/up` with your own hostname. Only enter the setup code after the browser shows a valid HTTPS connection.

## Where did it put everything?

The Compose settings and database login are under `~/.local/share/rubyboard-compose/clubboard`. The board keeps its files and keys under `/data/board` in the volume. Protect both. **Don’t run `docker compose down -v`.** It deletes the volumes.

If setup stops partway through, check what the installer already created before trying again.

## Check the board and make a backup

From the same source folder, use this Bash helper so Compose finds the right project. Change `clubboard` to the name you picked. For SQLite leave out `-f compose.postgresql.yaml`.

```bash
project=clubboard
state="$HOME/.local/share/rubyboard-compose/$project"
rubyboard_compose() {
  docker compose --env-file "$state/compose.env" -p "$project" \
    -f compose.yaml -f compose.install.yaml -f compose.postgresql.yaml "$@"
}
rubyboard_compose ps
rubyboard_compose exec -T board bin/board status
```

No owner yet and the code expired? Run `rubyboard_compose exec board bin/board token` in a private terminal.

Pause scheduled jobs first. Run this while the board is up. It briefly stops the web process so a picture can’t disappear halfway through the backup. PostgreSQL stays up.

```bash
(
  set -e
  trap 'rubyboard_compose up -d --wait --no-build board' EXIT
  rubyboard_compose stop board
  rubyboard_compose run --rm -T --no-deps board backup
)
```

Check that the board is healthy again before restarting jobs. To take an encrypted copy off the machine, use `rubyboard_compose cp board:/data/board/backups/FILENAME /your/private/folder/` with the name the backup command printed. Keep the matching `rails` and `backup` keys separately. [Try restoring it](server/backup.md).

## Routine jobs

Use the same Compose settings for [the regular jobs](server/operator.md). For example, `rubyboard_compose exec -T board bin/board task chat:purge` clears expired chat messages. The shell function only lasts as long as that terminal.
