# Deploy with Kamal

If you already deploy your Rails apps with Kamal, the two example files are in `ops/examples/kamal`. You can use them straight from the extracted download.

You’ll need Kamal 2.12 or newer, Docker and Buildx on your computer. On the x86-64 Linux server you’ll need Docker Engine and a dedicated SSH login with Docker access. Treat that login like root. Check the host key first.

## Set the hostname and registry

Point DNS at your server. Reserve ports 80 and 443 for Kamal Proxy. Keep port 3000 private. Use SSH keys. [Check who can see each forum](server/launch.md) before you invite people.

```sh
mkdir -p .kamal
cp -n ops/examples/kamal/deploy.yml.example config/deploy.yml
(umask 077; cp -n ops/examples/kamal/secrets.example .kamal/secrets)
```

Edit `config/deploy.yml`. Set the server address, SSH user, registry, image repository, registry user and lowercase hostname. For PostgreSQL use a separate empty database and a non-superuser login. The image has PostgreSQL 17 tools for servers 15–17.

In a private Bash terminal, use a registry token limited to that image. Choose a fresh tag for each build.

```bash
read -rs -p 'Registry token: ' KAMAL_REGISTRY_PASSWORD
printf '\n'
export KAMAL_REGISTRY_PASSWORD
export VERSION=0.5.0-beta.2
kamal config
kamal build deliver
kamal proxy boot
```

## Give the forum a home

SSH into the server and create the data directory once. The container runs as user 10001.

```sh
sudo mkdir -m 0700 /srv/rubyboard && sudo chown 10001:10001 /srv/rubyboard
```

Back on your computer, start the installer.

```sh
kamal app exec --interactive --version "$VERSION" kamal-init
```

Check the path and hostname, choose a database and pick starter forums or an empty board. For a remote database, use a URL the container can reach with `sslmode=verify-full` and a trusted root certificate. Paste it at the private prompt.

## Start the board

Use the same image tag and your own hostname in the health check.

```sh
kamal deploy --skip-push
curl --fail --show-error https://forum.example.com/up
kamal app exec --interactive --reuse 'bin/board token'
```

Take the code to `/setup` on your HTTPS site within 30 minutes. Choose the owner account, sign in and set up your authenticator. Keep the recovery codes private.

## Backups

```sh
kamal app exec --reuse 'bin/board status'
kamal app exec --reuse 'bin/board backup'
```

The file appears in `/srv/rubyboard/board/backups` on your host. Save a copy off the server and store the matching keys separately. [Check that you can get the board back](server/backup.md) before your next deploy.
