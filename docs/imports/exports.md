# Save a board export or an offline reader copy

Use the owner export if you need live posts, their source text and the recorded groups and grants. Use the reader archive if you want static pages a guest could read when the copy was made. For a full recovery use [backup and restore](../server/backup.md).

## Make the copy

Run this as the operator. Choose new absolute destinations outside the web root, under a parent you own with no group or public write access. Keep the owner export on encrypted storage. The files are private on disk, but the commands don’t encrypt them.

```sh
install -d -m 700 "$PWD/storage/exports"
bin/rails board:export DEST="$PWD/storage/exports/owner-01"
bin/rails board:archive DEST="$PWD/storage/exports/readers-01"
(cd storage/exports/owner-01 && sha256sum -c SHA256SUMS)
(cd storage/exports/readers-01 && sha256sum -c SHA256SUMS)
```

On an installed board set `DEST` before the command, as in `DEST=/srv/private/owner-01 bin/board task board:export`. Use `board:archive` for the reader copy. On staging use `RAILS_ENV=staging` and the server’s `RUBYBOARD_STAGE_DIR`.

Require a successful exit and verify the checksum list. Start again in a new directory after a failure. A long SQLite export can grow the write-ahead log, so allow space for that and the output.

## Check what you’re sharing

Open `index.html` in the reader copy while disconnected. Try a topic, a numbered reply and a photo. Posts and pictures are local. Sign-in, posting and search are absent. Changes to live access or moderation won’t remove anything from a copy you already gave out.

The owner export includes restricted live posts and released attachments. Start at `manifest.json` for the snapshot time, counts and file digests. Both formats omit removed posts, private messages, drafts, credentials and staff notes. People can still put private details in ordinary posts and photos. Review before sharing the reader copy and keep the owner copy private.
