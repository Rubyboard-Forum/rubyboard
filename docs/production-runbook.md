# Run RubyBoard behind nginx

You’ll find the [nginx site](../ops/examples/nginx.conf), [service](../ops/examples/rubyboard.service) and [settings](../ops/examples/board.env.example) in `ops/examples`. Read through them first.

If you used **Docker**, you only need the proxy. Use `127.0.0.1:3418` as the upstream. Skip the Ruby install and systemd service here.

## A fresh Linux host

Get the [Linux requirements](first-board.md) in place. These examples assume Ruby lives under `/opt/ruby`, the service user is `rubyboard` and PostgreSQL has an empty database ready.

Use a separate release account to prepare the code and bundle. Check the SHA-256 against the [published release](https://github.com/Rubyboard-Forum/rubyboard/releases) first.

```sh
sha256sum --check rubyboard.zip.sha256
unzip -q rubyboard.zip
cd rubyboard
export PATH=/opt/ruby/bin:/usr/local/bin:/usr/bin:/bin
export BUNDLE_PATH=/opt/rubyboard/bundle
export BUNDLE_DEPLOYMENT=1
export BUNDLE_WITHOUT=development:test
bundle install
bundle check
```

Put the extracted directory at `/opt/rubyboard/current`. Keep the code and bundle read-only for the service user. Don’t unpack over a running board.

## Install the examples

On a fresh server, from `/opt/rubyboard/current`, run these as the host administrator. If you have existing config files, merge the changes by hand. These commands replace files.

```sh
install -d -o rubyboard -g rubyboard -m 0700 /var/lib/rubyboard /opt/rubyboard/current/tmp
install -d -o root -g rubyboard -m 0750 /etc/rubyboard
install -o root -g rubyboard -m 0640 ops/examples/board.env.example /etc/rubyboard/board.env
install -o root -g root -m 0644 ops/examples/rubyboard.service /etc/systemd/system/rubyboard.service
install -o root -g root -m 0644 ops/examples/nginx.conf /etc/nginx/conf.d/rubyboard.conf
```

- In `/etc/rubyboard/board.env` put your lowercase hostname in `RUBYBOARD_HOST`. Leave out the scheme, path and port. Set an absolute `RUBYBOARD_DATA` path and leave the final folder for the installer to create.
- Use plain `NAME=value` lines. Keep this root-owned file free of commands, shell expansions and passwords. Leave `DATABASE_URL` and `PRIMARY_DATABASE_URL` unset.
- Replace every `forum.example.test` in the nginx site. Point it at your certificate and key. Keep just one default server per listener. Redirect HTTP to HTTPS.

```sh
systemd-analyze verify /etc/systemd/system/rubyboard.service
systemctl daemon-reload
nginx -t
```

## Start it

For a new board only, open a private terminal and run

```sh
sudo -u rubyboard -g rubyboard env -i PATH=/usr/bin:/bin /bin/sh
umask 077
set -a
. /etc/rubyboard/board.env
set +a
cd /opt/rubyboard/current
bundle check
bin/install --host "$RUBYBOARD_HOST" --data "$RUBYBOARD_DATA"
```

Save the owner code privately. Exit the service user's shell. From the administrator's shell run

```sh
systemctl start rubyboard
systemctl is-active rubyboard
nginx -t
systemctl reload nginx
```

Visit `/up` over HTTPS, then [claim the board](first-board.md#claim-the-first-account). [Check access and restore a backup](server/launch.md) before inviting members. Once everything works, `systemctl enable rubyboard` starts the service after a reboot.

The proxy must replace forwarded headers and keep setup and recovery URLs out of its logs. Leave the app port closed to the internet.
