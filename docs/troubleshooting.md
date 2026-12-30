# Something broke

Start in the release folder, using the same account and settings as the forum. Run `bin/board status` on an installed board. Don’t paste the whole terminal into a public issue. It might include private paths, an owner code or a connection URL.

## The installer won’t start

```sh
ruby --version
bundle check
vips --version
df -h "$RUBYBOARD_DATA"
```

If the data folder doesn’t exist yet, check free space on its parent.

- **Unsafe database path**. Check ownership and permissions. Use a real absolute path with no symlinks. Keep the board directory private, mode `0700`.
- **External database URLs are disabled**. Clear inherited `DATABASE_URL` and `PRIMARY_DATABASE_URL` settings.
- **PostgreSQL operation failed**. Check the login, TLS and permission to create objects in `public`. If the database and data directory don’t match, find the original pair before continuing.
- **Photo conversion failed**. Check JPEG and PNG support in libvips and available temporary space.

## The browser keeps redirecting

Check the lowercase hostname in the service and [proxy](production-runbook.md). TLS ends at the proxy. Replace forwarding headers there. Use `127.0.0.1:3000` for the Linux service or `127.0.0.1:3418` for Compose.

## I lost the setup code

If nobody has claimed the board, run `bin/board token` from a private terminal. For [Compose](container.md) use the helper from that guide. Already claimed it? See [staff recovery](admin/staff-recovery.md).

## Mail isn’t arriving

Check [SMTP settings](server/operator.md#outgoing-mail), the delivery job and your relay’s delivery log. A green `/up` doesn’t check your inbox.

## Pending migrations or a backup that won’t open

Follow the [upgrade steps](server/upgrade.md) for missing migrations. For a failed [restore](server/backup.md), check the file checksum and the original pair of keys. Keep the working copy untouched.
