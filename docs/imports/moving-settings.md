# Choose which old board settings to keep

A [private move](private-moves.md) can retain the board name, tagline, announcement, guest clock and page sizes. The destination keeps its own sign-up policy, mail settings, secrets and spam controls.

## Bring them into RubyBoard

After the move, open **Administration → Board settings** and choose the source. Compare old and current values, tick the ones you want and save. An empty announcement clears the current notice if you select it.

Check the results as a guest. A named clock follows seasonal changes. An offset like `UTC+05:45` stays fixed all year. Neither changes a member’s own clock. If a value won’t fit the RubyBoard limits, keep the original and write a shorter version in the settings form.

## Bring them back to a PHP board

A normal export sends the current settings. To export one earlier set instead, run the usual export with its source name.

```sh
SITE_SETTINGS_SOURCE=club-archive bin/board task board:move_out
```

A package holds one set of public settings. Keep the other source exports. On the stopped destination, prepare [protected history](protected-history.md) if you need to keep values the application can’t display.

Use `RESTORE_SITE_SETTINGS=yes` on both writes to adopt the compatible settings. With the destination’s offline environment set, a phpBB 3.3 return looks like this.

```sh
export RESTORE_SITE_SETTINGS=yes
bin/forum-move write phpbb33 "$DIRECTORY"
APPLY=reviewed_digest bin/forum-move write phpbb33 "$DIRECTORY"
unset RESTORE_SITE_SETTINGS
```

Review warnings before applying. Purge phpBB’s cache, clear SMF’s cache and check its board name in the admin panel, or rebuild MyBB’s `inc/settings.php`. Verify pagination and the guest clock. The bridge leaves SMF’s `Settings.php` alone. After another move, fields changed in the PHP application take precedence individually. The clock moves as one setting.
